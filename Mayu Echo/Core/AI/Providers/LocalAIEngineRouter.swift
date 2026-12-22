import Foundation

/// Tracks which session is using the models on this Mac. They can only write one reply at a
/// time, so starting another would cut off the first.
actor LocalModelUse {
    private var current: (session: UUID, reply: UUID)?

    /// A session can replace its own reply, but not another session's.
    ///
    /// - Returns: False if another session is using them.
    func begin(_ reply: UUID, for session: UUID) -> Bool {
        if let current, current.session != session {
            return false
        }

        current = (session, reply)
        return true
    }

    func end(_ reply: UUID) {
        if isWriting(reply) {
            current = nil
        }
    }

    func isWriting(_ reply: UUID) -> Bool {
        current?.reply == reply
    }

    func isUsed(by session: UUID) -> Bool {
        current?.session == session
    }

    /// Whether any session is writing a reply.
    var isInUse: Bool {
        current != nil
    }
}

actor LocalAIEngineRouter: LLMEngine {
    /// One router for the whole app. Chat and the AI Models screen used to create their own,
    /// so loading a model on one screen loaded a second multi-gigabyte copy for the other.
    ///
    /// Chats use `forSession()` instead. It shares these models, but not API requests.
    static let shared = LocalAIEngineRouter()

    private let mlxEngine: MLXEngine
    private let llamaCppEngine: LlamaCppEngine
    private let remoteAPIEngine: RemoteAPIEngine
    private let localModelUse: LocalModelUse
    private let sessionID = UUID()

    init(
        mlxEngine: MLXEngine = MLXEngine(),
        llamaCppEngine: LlamaCppEngine = LlamaCppEngine(),
        remoteAPIEngine: RemoteAPIEngine = RemoteAPIEngine(),
        localModelUse: LocalModelUse = LocalModelUse()
    ) {
        self.mlxEngine = mlxEngine
        self.llamaCppEngine = llamaCppEngine
        self.remoteAPIEngine = remoteAPIEngine
        self.localModelUse = localModelUse
    }

    /// A router for one chat session. Sessions share the models in memory, but each has its
    /// own API connection. One session's reply, or its Stop button, can't cut off another's.
    static func forSession() -> LocalAIEngineRouter {
        LocalAIEngineRouter(
            mlxEngine: shared.mlxEngine,
            llamaCppEngine: shared.llamaCppEngine,
            localModelUse: shared.localModelUse
        )
    }

    func availableModels() async throws -> [LLMModel] {
        let mlxModels = (try? await mlxEngine.availableModels()) ?? []
        let llamaCppModels = (try? await llamaCppEngine.availableModels()) ?? []
        let apiModels = (try? await remoteAPIEngine.availableModels()) ?? []

        return LLMModelCatalog.mergedModels(
            defaults: mlxModels + llamaCppModels + apiModels,
            custom: LLMModelCatalog.customModels()
        )
    }

    func load(model: LLMModel) async throws {
        // A reply being written may be using the other engine's model.
        if await !localModelUse.isInUse {
            await unloadOtherLocalEngine(than: model.provider)
        }

        try await engine(for: model.provider).load(model: model)
    }

    func unload(model: LLMModel) async throws {
        switch model.provider {
        case .api:
            break
        case .mlx:
            await mlxEngine.unload(model: model)
        case .llamaCpp:
            try await llamaCppEngine.unload(model: model)
        }
    }

    /// Frees a model on this Mac once no reply is using it, in this session or another. Never
    /// cuts a reply short.
    func unloadWhenIdle(model: LLMModel) async {
        switch model.provider {
        case .api:
            break
        case .mlx:
            await mlxEngine.unloadWhenIdle(model: model)
        case .llamaCpp:
            await llamaCppEngine.unloadWhenIdle(model: model)
        }
    }

    /// Frees the model in the local engine that isn't `provider`'s. Each engine only keeps one
    /// model, but together they could hold two multi-gigabyte models at once.
    private func unloadOtherLocalEngine(than provider: LLMModel.Provider) async {
        switch provider {
        case .api:
            break
        case .mlx:
            await llamaCppEngine.unloadCurrentModel()
        case .llamaCpp:
            await mlxEngine.unloadCurrentModel()
        }
    }

    /// Whether a model is in memory and ready. API models are always ready.
    func isLoaded(_ model: LLMModel) async -> Bool {
        switch model.provider {
        case .api:
            return true
        case .mlx:
            return await mlxEngine.isLoaded(model)
        case .llamaCpp:
            return await llamaCppEngine.isLoaded(model)
        }
    }

    func streamChat(
        messages: [LLMMessage],
        model: LLMModel,
        options: LLMGenerationOptions,
        toolAccess: AgentToolAccess
    ) async -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let engine = engine(for: model.provider)

        guard model.provider != .api else {
            return await engine.streamChat(
                messages: messages, model: model, options: options, toolAccess: toolAccess
            )
        }

        let reply = UUID()

        guard await localModelUse.begin(reply, for: sessionID) else {
            return AsyncThrowingStream { $0.finish(throwing: LLMEngineError.localModelInUse) }
        }

        // Only one local reply is written at a time, and now it's this one, so the other
        // engine's model isn't in use. Free it before this engine loads its own.
        await unloadOtherLocalEngine(than: model.provider)

        let events = await engine.streamChat(
            messages: messages, model: model, options: options, toolAccess: toolAccess
        )

        return tracking(reply, from: engine, events: events)
    }

    /// Passes a local model's reply along, and lets other sessions use the model once it's
    /// finished.
    private func tracking(
        _ reply: UUID,
        from engine: any LLMEngine,
        events: AsyncThrowingStream<LLMStreamEvent, Error>
    ) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let use = localModelUse
        let output = AsyncThrowingStream<LLMStreamEvent, Error>.makeStream(of: LLMStreamEvent.self)

        let task = Task {
            var failure: Error?

            do {
                for try await event in events {
                    output.continuation.yield(event)
                }
            } catch {
                failure = error
            }

            // If this session has already started another reply, that stopped this one, and
            // stopping it again would cut off the new reply.
            if Task.isCancelled, await use.isWriting(reply) {
                await engine.cancel()
            }

            await use.end(reply)
            output.continuation.finish(throwing: failure)
        }

        output.continuation.onTermination = { @Sendable reason in
            if case .cancelled = reason {
                task.cancel()
            }
        }

        return output.stream
    }

    func cancel() async {
        await remoteAPIEngine.cancel()

        // Another session may be using these.
        if await localModelUse.isUsed(by: sessionID) {
            await mlxEngine.cancel()
            await llamaCppEngine.cancel()
        }
    }

    private func engine(for provider: LLMModel.Provider) -> any LLMEngine {
        switch provider {
        case .mlx:
            return mlxEngine
        case .llamaCpp:
            return llamaCppEngine
        case .api:
            return remoteAPIEngine
        }
    }
}
