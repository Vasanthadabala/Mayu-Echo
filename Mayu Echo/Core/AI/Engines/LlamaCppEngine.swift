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
    private var generationTask: Task<Void, Never>?
    private var generationID: UUID?
    /// Stops a reply at once, in the middle of a decode too. The loop that writes a reply never
    /// suspends, so nothing else could reach it before the reply has ended.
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

    /// Frees a model once nothing is using it. Never cuts a reply short.
    func unloadWhenIdle(model: LLMModel) async {
        await waitForIdle()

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

        // Nothing has used the new context yet, so it's safe to set up from here.
        stopFlag.install(on: instance.core.llamaContext)

        llm = instance
        loadedModelID = model.id
        loadedContextChoice = contextChoice
    }

    /// Only call when no reply is running (see `waitForIdle`).
    private func releaseModel() {
        llm = nil
        loadedModelID = nil
    }

    /// The loaded instance, with nothing left in its KV cache from an earlier reply. The whole
    /// conversation is sent again for each reply, so it has to start from an empty one.
    private func instanceForReply(to model: LLMModel) async throws -> LLM {
        try loadModel(model)

        guard let llm, await llm.core.prepareForReply(stopFlag: stopFlag) else {
            throw LLMEngineError.modelNotLoaded
        }

        return llm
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

            let template = format.template(systemPrompt: format.hasSystemTurn ? systemPrompt : nil)
            let prompt = await llm.core.tokens(in: template.preprocess(lastMessage.content, history), startsText: true)
            let filterBox = FilterBox()
            // This engine doesn't end a reply's thinking and carry on, so any thinking shares the
            // level's limit with the answer. (The GGUF models Mayu offers don't think.) The
            // window is fixed when the model loads, so the reply gets only the part kept for it.
            let contextLength = clampedContextLength(for: downloader.ggufModelWithLocalStatus(model))
            // Requests are made to fit by estimate. When a prompt is really longer than the
            // window, llama.cpp can't read it. Said here, so less is sent instead.
            let window = await min(contextLength, llm.core.contextSize ?? contextLength)

            guard prompt.count < window else {
                throw LLMEngineError.contextOverflow(
                    "This conversation is too long for the model’s context size. Start a new chat, or send /compact to summarize it."
                )
            }

            let kept = LocalReplyLimits(
                intelligence: options.intelligence,
                limitsThinking: false,
                longestReply: options.maxTokens,
                contextLength: contextLength,
                available: TokenBudget(
                    contextLength: contextLength,
                    requestedReply: options.maxTokens
                ).reservedReply
            ).answer
            // Never past the end of the window, where the reply would stop without saying why.
            let replyLimit = min(kept, max(window - prompt.count - 2, 1))
            let stopFlag = self.stopFlag

            let ending = await withTaskCancellationHandler {
                await llm.core.writeReply(
                    to: prompt,
                    stopSequence: template.stopSequence,
                    temperature: Float(options.temperature),
                    topP: Float(options.topP),
                    limit: replyLimit,
                    stopFlag: stopFlag
                ) { text in
                    // In tool mode, the filter holds back anything that might be a tool call so
                    // the raw block never flashes into the chat.
                    let visible = offersTools ? filterBox.filter.consume(text) : text

                    if !visible.isEmpty {
                        continuation.yield(.token(visible))
                    }
                }
            } onCancel: {
                stopFlag.raise()
            }

            if offersTools {
                continuation.finishToolAwareStream(&filterBox.filter)
            }

            switch ending {
            case .finished, .stopped:
                break
            case .reachedLimit:
                continuation.yield(.reachedTokenLimit)
            case .failed:
                throw LLMEngineError.localReplyFailed(model.displayName)
            }

            continuation.yield(.completed)
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }

    /// Carries the filter out of the closure that gets the reply's text without capturing a
    /// mutable `var` across the concurrent boundary. It's only used by one side at a time: the
    /// closure while the reply is written, then the engine once `writeReply` has returned.
    private nonisolated final class FilterBox: @unchecked Sendable {
        var filter = ToolAwareStreamFilter()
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

/// Joins the raw bytes of a reply's tokens into text, giving out only whole characters.
///
/// A token can hold just part of a character: an emoji is often split over two to four of them.
/// Those bytes mean nothing on their own, so they're kept until the rest has arrived.
nonisolated struct TokenTextJoiner {
    /// The start of a character whose other bytes haven't arrived yet. When the reply ends
    /// first, it's left out, as there's nothing to show for it.
    private var unfinished: [UInt8] = []

    /// Adds a token's bytes and returns the text that's complete with them.
    mutating func consume(_ bytes: [UInt8]) -> String {
        unfinished += bytes
        let complete = unfinished.count - Self.unfinishedLength(of: unfinished)

        guard complete > 0 else {
            return ""
        }

        let text = String(decoding: unfinished[..<complete], as: UTF8.self)
        unfinished.removeFirst(complete)
        return text
    }

    /// How many bytes at the end are the start of a character that needs more of them.
    private static func unfinishedLength(of bytes: [UInt8]) -> Int {
        // A character has at most four bytes, so an unfinished one has at most three.
        for length in 1...3 where length <= bytes.count {
            let characterLength: Int

            switch bytes[bytes.count - length] {
            case 0x80...0xBF:
                // Belongs to a character that starts further back.
                continue
            case 0xC2...0xDF:
                characterLength = 2
            case 0xE0...0xEF:
                characterLength = 3
            case 0xF0...0xF4:
                characterLength = 4
            default:
                characterLength = 1
            }

            return characterLength > length ? length : 0
        }

        return 0
    }
}

/// Lets the engine stop a reply that llama.cpp is in the middle of.
nonisolated final class LlamaStopFlag: Sendable {
    private let flag = Atomic<Bool>(false)

    var isRaised: Bool {
        flag.load(ordering: .relaxed)
    }

    func raise() {
        flag.store(true, ordering: .relaxed)
    }

    func lower() {
        flag.store(false, ordering: .relaxed)
    }

    /// Has llama.cpp check this flag while it decodes, and give up when it's raised. The
    /// decode then fails, which ends the reply at once.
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
        }, data)
    }
}

/// Why a reply ended.
private nonisolated enum LlamaReplyEnding {
    case finished
    case reachedLimit
    case stopped
    /// llama.cpp couldn't carry on, such as when memory ran out.
    case failed
}

private extension LLMCore {
    /// LLM.swift keeps its llama.cpp context private, and reading it by reflection is the only
    /// way to reach it without forking the package. Nil if a later version renames it, and then
    /// no reply can be written.
    nonisolated var llamaContext: OpaquePointer? {
        Mirror(reflecting: self).children.first { $0.label == "context" }?.value as? OpaquePointer
    }

    /// How many tokens the context really holds, which is less than was asked for when the
    /// model was trained on less. Nil if the context can't be reached.
    ///
    /// Never more than llama.cpp reads at once. It rounds the context up but not that, and quits
    /// the app when it's given more.
    var contextSize: Int? {
        llamaContext.map { Int(min(llama_n_ctx($0), llama_n_batch($0))) }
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

    /// Writes a reply to `prompt`, one token at a time, giving out its text as it goes. Only call
    /// after `prepareForReply`.
    ///
    /// LLM.swift has a loop for this, but it turns each token into text on its own and drops
    /// those that aren't whole characters, so replies lost their emoji. It also adds an empty
    /// character to the stop sequence, which then never matched.
    ///
    /// - Parameter limit: The most tokens to write.
    func writeReply(
        to prompt: [Token],
        stopSequence: String?,
        temperature: Float,
        topP: Float,
        limit: Int,
        stopFlag: LlamaStopFlag,
        onText: @Sendable (String) -> Void
    ) -> LlamaReplyEnding {
        guard let context = llamaContext,
              let vocabulary = llama_model_get_vocab(llama_get_model(context)),
              let sampler = llama_sampler_chain_init(llama_sampler_chain_default_params()) else {
            return .failed
        }

        defer { llama_sampler_free(sampler) }

        llama_sampler_chain_add(sampler, llama_sampler_init_top_k(40))
        llama_sampler_chain_add(sampler, llama_sampler_init_top_p(topP, 1))
        llama_sampler_chain_add(sampler, llama_sampler_init_temp(temperature))
        // This one has llama.cpp pick a new seed each time, so trying again gives another reply.
        llama_sampler_chain_add(sampler, llama_sampler_init_dist(UInt32(LLAMA_DEFAULT_SEED)))

        let stopTokens = stopSequence.map { tokens(in: $0, startsText: false) } ?? []
        var joiner = TokenTextJoiner()
        var reply: [Token] = []
        var unread = prompt

        while !stopFlag.isRaised {
            let isRead = unread.withUnsafeMutableBufferPointer { tokens in
                llama_decode(context, llama_batch_get_one(tokens.baseAddress, Int32(tokens.count))) == 0
            }

            // A decode also fails when the flag is raised partway through it.
            guard isRead else {
                return stopFlag.isRaised ? .stopped : .failed
            }

            let token = llama_sampler_sample(sampler, context, -1)

            if llama_vocab_is_eog(vocabulary, token) {
                return .finished
            }

            reply.append(token)

            if !stopTokens.isEmpty, reply.suffix(stopTokens.count) == stopTokens[...] {
                return .finished
            }

            // Only once there's a token past the limit was the reply really cut off.
            if reply.count > limit {
                return .reachedLimit
            }

            let text = joiner.consume(bytes(of: token, in: vocabulary))

            if !text.isEmpty {
                onText(text)
            }

            unread = [token]
        }

        return .stopped
    }

    /// The tokens for a text. LLM.swift's own `encode` adds an empty character at the end.
    ///
    /// - Parameter startsText: Whether to add the token that some models start every text with.
    func tokens(in text: String, startsText: Bool) -> [Token] {
        guard let context = llamaContext,
              let vocabulary = llama_model_get_vocab(llama_get_model(context)) else {
            return []
        }

        let length = Int32(text.utf8.count)
        var tokens = [Token](repeating: 0, count: Int(length) + 2)
        var count = llama_tokenize(vocabulary, text, length, &tokens, Int32(tokens.count), startsText, true)

        // Negative when there are more than there was room for.
        if count < 0 {
            tokens = [Token](repeating: 0, count: Int(-count))
            count = llama_tokenize(vocabulary, text, length, &tokens, Int32(tokens.count), startsText, true)
        }

        return Array(tokens.prefix(max(Int(count), 0)))
    }

    /// A token's own bytes, which may be only part of a character. None for control tokens.
    private func bytes(of token: Token, in vocabulary: Vocab) -> [UInt8] {
        var buffer = [CChar](repeating: 0, count: 32)
        var count = llama_token_to_piece(vocabulary, token, &buffer, Int32(buffer.count), 0, false)

        // Negative when there are more than there was room for.
        if count < 0 {
            buffer = [CChar](repeating: 0, count: Int(-count))
            count = llama_token_to_piece(vocabulary, token, &buffer, Int32(buffer.count), 0, false)
        }

        return buffer.prefix(max(Int(count), 0)).map { UInt8(bitPattern: $0) }
    }
}
