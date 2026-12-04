import AppKit
import Foundation
import Combine
import SwiftData

/// A model-proposed action (file edit or shell command) awaiting the user's decision.
enum PendingToolProposal: Identifiable {
    case edit(ProjectFileEditProposal)
    case command(ProjectCommandProposal)

    var id: UUID {
        switch self {
        case .edit(let proposal): return proposal.id
        case .command(let proposal): return proposal.id
        }
    }

    var toolCallID: String {
        switch self {
        case .edit(let proposal): return proposal.toolCallID
        case .command(let proposal): return proposal.toolCallID
        }
    }

    var isEdit: Bool {
        if case .edit = self {
            return true
        }

        return false
    }
}

/// A message written while the agent was busy, sent when it finishes.
struct QueuedPrompt: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let attachments: [MessageAttachment]
}

/// Everything one agent turn needs. It's captured when the turn starts, so changing the
/// model or settings partway through doesn't affect work already under way.
private struct AgentTurn {
    let id: UUID
    let model: LLMModel
    let options: LLMGenerationOptions
    let toolAccess: AgentToolAccess
    var projectContext: ProjectAgentContext?
    /// The full request so far, including each tool call and its result. It's shortened to
    /// fit the context window only when sent, so nothing is lost for good.
    var requestMessages: [LLMMessage] = []
    var iteration = 0
}

/// A turn that's paused until the user decides on every proposed action.
private struct PausedTurn {
    var turn: AgentTurn
    var undecided: Set<UUID>
}

@MainActor
final class ChatSessionViewModel: ObservableObject {
    /// A file edit's content growing live as the model streams it, shown before the
    /// tool call finishes and the real (accept/reject) proposal card appears.
    struct LiveEditPreview: Identifiable {
        let id = UUID()
        let path: String?
        let content: String
    }

    /// A command that's running now, with the latest part of its output.
    struct LiveCommand: Identifiable, Equatable {
        let id = UUID()
        let command: String
        var output = ""
    }

    @Published private(set) var messages: [LLMMessage] = []
    @Published private(set) var isGenerating = false
    @Published private(set) var isCompacting = false
    @Published private(set) var availableModels: [LLMModel]
    @Published var selectedModel: LLMModel
    @Published var generationOptions = LLMGenerationOptions()
    /// What the agent may do, and how much it does without asking.
    @Published var agentMode: AgentMode = .manual {
        didSet {
            if !agentMode.isReadOnly {
                lastExecutionMode = agentMode
            }
        }
    }
    /// File edits and shell commands proposed by the model that are awaiting approval.
    @Published private(set) var pendingProposals: [PendingToolProposal] = []
    /// The in-progress edit_file content, updated live as it streams in.
    @Published private(set) var liveEditPreview: LiveEditPreview?
    @Published private(set) var liveCommand: LiveCommand?
    /// The agent's current task list.
    @Published private(set) var todos: [AgentTodo] = []
    /// Messages waiting for the agent to finish.
    @Published private(set) var queuedPrompts: [QueuedPrompt] = []
    /// Speed and token counts for responses generated since the app opened.
    @Published private(set) var generationStats: [LLMMessage.ID: GenerationStats] = [:]
    /// Why the last turn failed. Kept out of the transcript so the model never reads an error
    /// as something it said.
    @Published private(set) var turnError: String?
    /// A short status message, such as the result of restoring a checkpoint.
    @Published var notice: String?
    /// Set by `/clear`, so the view can ask before deleting anything.
    @Published var isConfirmingClear = false
    @Published private(set) var slashCommands = SlashCommandCatalog.builtIns

    private let engine: LocalAIEngineRouter
    private let terminalRunner = TerminalCommandRunner()
    private var includeProjectContext = true
    private var includeGitChanges = true
    private var projectContextTokenBudget = LLMModel.defaultWorkingContextLength
    private var allowTerminalCommands = true
    private var requireTerminalConfirmation = true
    private var commandAllowlist: [String] = []
    private var verifyEdits = true
    private var userRules = ""
    private var notifyWhenFinished = true
    private var keepModelLoaded = true
    private var autoLoadSelectedModel = true
    private var lastExecutionMode: AgentMode = .manual
    private var streamTask: Task<Void, Never>?
    private var modelRefreshTask: Task<Void, Never>?
    /// Approved actions still being applied. Tracked so Stop can end an approved command.
    private var approvalTasks: [Task<Void, Never>] = []
    private var slashCommandTask: Task<Void, Never>?
    private var modelContext: ModelContext?
    private var activeItem: Item?
    private var activeItemID: PersistentIdentifier?
    /// Queued messages for chats that aren't open, so switching chats doesn't lose them.
    private var savedQueues: [PersistentIdentifier: [QueuedPrompt]] = [:]
    private var persistedMessages: [LLMMessage.ID: ChatMessageRecord] = [:]
    private var currentAssistantMessageID: LLMMessage.ID?
    private var pausedTurn: PausedTurn?
    /// Identifies the current turn. Work that finishes after the user stops or switches chats
    /// no longer matches, so it's discarded instead of landing in the wrong conversation.
    private var currentTurnID: UUID?
    private let maxToolLoopIterations = 30
    /// How often streamed text is added to the transcript. Updating on every token would
    /// redraw the conversation hundreds of times a second.
    private static let streamUpdateInterval: TimeInterval = 0.05

    init(engine: LocalAIEngineRouter? = nil, downloader: HuggingFaceModelDownloader? = nil) {
        let resolvedDownloader = downloader ?? HuggingFaceModelDownloader()
        let resolvedModels = LLMModelCatalog.allModels.map {
            Self.resolvedModel($0, downloader: resolvedDownloader)
        }

        self.engine = engine ?? LocalAIEngineRouter.shared
        self.availableModels = resolvedModels
        self.selectedModel = resolvedModels.first ?? LLMModel.qwen25Coder7BInstruct4Bit
    }

    /// The chat this session is working on.
    var activeChatID: PersistentIdentifier? {
        activeItemID
    }

    func configure(item: Item?, modelContext: ModelContext) {
        self.modelContext = modelContext
        refreshAvailableModels()

        if activeItemID == item?.persistentModelID {
            activeItem = item

            if !isGenerating && messages.isEmpty && item != nil {
                loadSavedMessages()
            }

            return
        }

        cancel()

        if let activeItemID {
            savedQueues[activeItemID] = queuedPrompts.isEmpty ? nil : queuedPrompts
        }

        activeItem = item
        activeItemID = item?.persistentModelID
        queuedPrompts = activeItemID.flatMap { savedQueues.removeValue(forKey: $0) } ?? []
        turnError = nil
        notice = nil
        isConfirmingClear = false
        loadSavedMessages()
        refreshSlashCommands()
    }

    // MARK: - Sending

    /// Sends a message, or queues it if the agent is busy.
    func send(_ text: String, attachments: [MessageAttachment] = []) {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !prompt.isEmpty || !attachments.isEmpty else {
            return
        }

        if isGenerating {
            queuedPrompts.append(QueuedPrompt(text: prompt, attachments: attachments))
        } else {
            dispatch(prompt, attachments: attachments)
        }
    }

    func removeQueuedPrompt(_ prompt: QueuedPrompt) {
        queuedPrompts.removeAll { $0.id == prompt.id }
    }

    /// Sends a queued message now, stopping whatever the agent is doing.
    func sendQueuedPromptNow(_ prompt: QueuedPrompt) {
        guard queuedPrompts.contains(where: { $0.id == prompt.id }) else {
            return
        }

        removeQueuedPrompt(prompt)

        if isGenerating {
            cancel()
        }

        dispatch(prompt.text, attachments: prompt.attachments)
    }

    /// Leaves Plan mode and has the agent carry out the plan it just wrote.
    func buildPlan() {
        guard agentMode == .plan, !isGenerating else {
            return
        }

        agentMode = lastExecutionMode
        dispatch("Implement the plan above. Track each step with update_todos.", attachments: [])
    }

    /// True when Plan mode has produced something the user could build.
    var canBuildPlan: Bool {
        guard agentMode == .plan, !isGenerating, turnError == nil, activeProjectPath != nil,
              let last = messages.last, last.role == .assistant else {
            return false
        }

        return !ReasoningText.split(last.content).answer.isEmpty
    }

    private func dispatch(_ prompt: String, attachments: [MessageAttachment]) {
        turnError = nil
        notice = nil

        // `$ command` runs a command the user typed. It's separate from the model's
        // `run_terminal_command` tool, and doesn't ask because the user just wrote it.
        if prompt.hasPrefix("$ ") {
            startTerminalCommand(String(prompt.dropFirst(2)), userPrompt: prompt)
            return
        }

        guard let invocation = SlashCommandCatalog.invocation(for: prompt, commands: slashCommands) else {
            startTurn(text: prompt, attachments: attachments)
            return
        }

        switch invocation.command.behavior {
        case .terminal:
            startTerminalCommand(invocation.arguments, userPrompt: prompt)

        case .compact:
            compactConversation()

        case .clear:
            isConfirmingClear = !messages.isEmpty

        case .mode(let mode):
            agentMode = mode

            if invocation.arguments.isEmpty && attachments.isEmpty {
                notice = "\(mode.title) mode. \(mode.subtitle)."
            } else {
                startTurn(text: invocation.arguments, attachments: attachments)
            }

        case .prompt(let template):
            let instructions = MessageAttachment.command(
                name: "/\(invocation.command.name)",
                instructions: SlashCommandCatalog.expand(template, arguments: invocation.arguments)
            )
            startTurn(text: prompt, attachments: [instructions] + attachments)
        }
    }

    private func startTurn(text: String, attachments: [MessageAttachment]) {
        appendMessage(LLMMessage(
            role: .user,
            content: text,
            attachments: attachments.isEmpty ? nil : attachments
        ))
        updateActiveChatMetadata(with: text.isEmpty ? attachments.first?.name ?? "" : text)
        streamAssistantResponse()
    }

    /// Tries again after a failure, keeping the tool calls that already worked.
    func retry() {
        guard turnError != nil, !isGenerating else {
            return
        }

        // Remove a reply that was cut off. Otherwise the model would be asked to respond to
        // its own unfinished message.
        if let last = messages.last, last.role == .assistant, last.toolCalls?.isEmpty ?? true {
            removeMessages(from: messages.count - 1)
        }

        guard !messages.isEmpty else {
            turnError = nil
            return
        }

        streamAssistantResponse()
    }

    func dismissError() {
        turnError = nil
    }

    // MARK: - Commands the user types

    private func startTerminalCommand(_ rawCommand: String, userPrompt: String) {
        let command = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)

        guard allowTerminalCommands else {
            notice = "Terminal commands are turned off in Settings → Agent."
            return
        }

        guard !command.isEmpty else {
            notice = "Add a command to run, like /terminal git status."
            return
        }

        appendMessage(LLMMessage(role: .user, content: userPrompt))

        // Saved up front, so there's still a record if the app quits while it runs.
        let toolMessage = LLMMessage(role: .tool, content: ToolOutcome.cancelledMessage)
        appendMessage(toolMessage)
        updateActiveChatMetadata(with: userPrompt)
        saveContext()

        let turnID = beginTurn()
        let projectPath = activeProjectPath
        let bookmarkData = activeProjectBookmarkData

        streamTask = Task { [weak self] in
            guard let self else {
                return
            }

            let result = await self.runCommand(
                command,
                // The user chose to run this, so give it as long as we allow.
                timeout: TerminalCommandRunner.maximumTimeout,
                workingDirectoryPath: projectPath,
                bookmarkData: bookmarkData
            )

            guard self.isCurrent(turnID) else {
                return
            }

            // Clipped like the model's own commands: this is sent with every later request,
            // and a long build log would otherwise overflow the model's context.
            let limit = min(
                ProjectAgentTools.maxToolResultCharacters,
                max(2_000, self.selectedModel.workingContextLength)
            )
            self.updateMessage(toolMessage.id) {
                $0.content = self.terminalResultContent(result, outputLimit: limit)
            }
            self.endTurn(turnID)
        }
    }

    /// Runs a command and shows its output live. Cancelling the task stops the command.
    private func runCommand(
        _ command: String,
        timeout: TimeInterval,
        workingDirectoryPath: String?,
        bookmarkData: Data?
    ) async -> TerminalCommandResult {
        let live = LiveCommand(command: command)
        let tail = OutputTail()
        liveCommand = live

        // Update the view at a steady pace, however quickly the command prints.
        let refresher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                let output = tail.text

                guard !Task.isCancelled, let self, self.liveCommand?.id == live.id else {
                    return
                }

                if self.liveCommand?.output != output {
                    self.liveCommand?.output = output
                }
            }
        }

        defer {
            refresher.cancel()

            if liveCommand?.id == live.id {
                liveCommand = nil
            }
        }

        return await terminalRunner.run(
            command: command,
            workingDirectoryPath: workingDirectoryPath,
            bookmarkData: bookmarkData,
            timeout: timeout,
            onOutput: { tail.append($0) }
        )
    }

    private func terminalResultContent(_ result: TerminalCommandResult, outputLimit: Int = .max) -> String {
        let duration = formattedDuration(result.duration)
        let headline: String

        switch result.ending {
        case .exited:
            headline = "Terminal command finished with exit code \(result.exitCode) in \(duration)."
        case .timedOut:
            headline = "Terminal command was stopped because it reached its time limit (\(duration)). Any output so far is below."
        case .cancelled:
            headline = "Terminal command was stopped by the user after \(duration). Any output so far is below."
        }

        let output = ProjectAgentTools.clippedCommandOutput(result.combinedOutput, limit: outputLimit)

        return """
        \(headline)

        Working directory: `\(result.workingDirectoryPath)`

        ```bash
        $ \(escapedFenceContent(result.command))
        ```

        ```text
        \(escapedFenceContent(output))
        ```
        """
    }

    private func escapedFenceContent(_ text: String) -> String {
        text.replacingOccurrences(of: "```", with: "`\u{200B}``")
    }

    private func formattedDuration(_ duration: TimeInterval) -> String {
        if duration < 1 {
            return "\(Int((duration * 1_000).rounded()))ms"
        }

        return String(format: "%.1fs", duration)
    }

    // MARK: - Editing the conversation

    @discardableResult
    func regenerateResponse(for assistantMessageID: LLMMessage.ID) -> Bool {
        if isGenerating {
            cancel()
        }

        guard let assistantIndex = messages.firstIndex(where: { $0.id == assistantMessageID && $0.role == .assistant }),
              let userIndex = messages[..<assistantIndex].lastIndex(where: { $0.role == .user }) else {
            return false
        }

        removeMessages(from: userIndex + 1)
        activeItem?.timestamp = Date()
        streamAssistantResponse()
        return true
    }

    func exportConversationMarkdown() -> String {
        var markdown = "# \(activeItem?.title ?? "Conversation")\n\n"
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short

        for message in messages {
            let roleHeader: String
            switch message.role {
            case .user:
                roleHeader = "### User (\(formatter.string(from: message.createdAt)))"
            case .assistant:
                roleHeader = "### Assistant (\(selectedModel.displayName))"
            case .tool:
                roleHeader = "### Tool Result (\(message.toolName ?? "tool"))"
            case .system:
                roleHeader = ConversationHistory.isSummary(message) ? "### Conversation summary" : "### System"
            }

            let attachments = (message.attachments ?? [])
                .filter { $0.kind != .command }
                .map { "_Attached: \($0.name)_\n\n" }
                .joined()

            markdown += "\(roleHeader)\n\n\(attachments)\(message.content)\n\n---\n\n"
        }

        return markdown
    }

    func clearMessages() {
        if isGenerating {
            cancel()
        }

        removeMessages(from: 0)
        queuedPrompts = []
        turnError = nil
        notice = nil
        saveContext()
    }

    @discardableResult
    func updateUserMessageAndRegenerate(id: LLMMessage.ID, content: String) -> Bool {
        let editedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !editedContent.isEmpty else {
            return false
        }

        if isGenerating {
            cancel()
        }

        guard let index = messages.firstIndex(where: { $0.id == id && $0.role == .user }) else {
            return false
        }

        updateMessage(id) { message in
            message.content = editedContent
            // The old command's instructions include the text that was just edited, so
            // rebuild them or drop them.
            message.attachments = self.attachments(message.attachments, updatedFor: editedContent)
        }
        removeMessages(from: index + 1)
        activeItem?.timestamp = Date()
        streamAssistantResponse()
        return true
    }

    private func attachments(
        _ attachments: [MessageAttachment]?,
        updatedFor text: String
    ) -> [MessageAttachment]? {
        var updated = (attachments ?? []).filter { $0.kind != .command }

        if let invocation = SlashCommandCatalog.invocation(for: text, commands: slashCommands),
           case .prompt(let template) = invocation.command.behavior {
            updated.insert(.command(
                name: "/\(invocation.command.name)",
                instructions: SlashCommandCatalog.expand(template, arguments: invocation.arguments)
            ), at: 0)
        }

        return updated.isEmpty ? nil : updated
    }

    // MARK: - Turns

    private func beginTurn() -> UUID {
        streamTask?.cancel()

        let turnID = UUID()
        currentTurnID = turnID
        isGenerating = true
        turnError = nil
        return turnID
    }

    private func isCurrent(_ turnID: UUID) -> Bool {
        currentTurnID == turnID && !Task.isCancelled
    }

    /// Finishes a turn, then sends the next queued message. After an error the queue waits,
    /// because the messages in it probably depend on the turn that failed.
    private func endTurn(_ turnID: UUID, error: Error? = nil) {
        guard currentTurnID == turnID else {
            return
        }

        currentTurnID = nil
        pausedTurn = nil
        approvalTasks = []
        liveEditPreview = nil
        isGenerating = false
        isCompacting = false
        cleanupEmptyAssistantPlaceholder()
        resolveInterruptedToolCalls()

        if let error, !Self.isCancellation(error) {
            turnError = error.localizedDescription
        }

        saveContext()

        // Some queued items (like /clear or /plan with no text) don't start a turn, so keep
        // going until one does or the queue is empty.
        var didDispatch = false
        while turnError == nil, !isGenerating, !queuedPrompts.isEmpty {
            let next = queuedPrompts.removeFirst()
            dispatch(next.text, attachments: next.attachments)
            didDispatch = true
        }

        guard !isGenerating else {
            return
        }

        // If the other session is using the model, unloading it would cut off its reply.
        if case LLMEngineError.localModelInUse? = error as? LLMEngineError {
            // Leave it loaded.
        } else {
            unloadModelIfNeeded()
        }

        if !didDispatch || turnError != nil {
            requestAttention()
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// Bounces the Dock icon if the app is in the background. Unlike a notification, this
    /// doesn't need permission.
    private func requestAttention() {
        if notifyWhenFinished, !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    private func unloadModelIfNeeded() {
        guard !keepModelLoaded, selectedModel.provider != .api else {
            return
        }

        let model = selectedModel

        Task { [weak self, engine] in
            // Another turn may have started, and would only have to load it again.
            guard self?.isGenerating == false else {
                return
            }

            try? await engine.unload(model: model)
        }
    }

    /// Adds an empty reply and has the model respond to everything before it.
    private func streamAssistantResponse() {
        let turnID = beginTurn()
        let chatMessages = messages
        appendAssistantPlaceholder()
        saveContext()

        let model = selectedModel
        let projectPath = activeProjectPath
        let bookmarkData = activeProjectBookmarkData
        // Tool-calling works for every engine: the API engines use native tool schemas,
        // while local MLX/llama.cpp use the prompt-based LocalToolProtocol.
        let turn = AgentTurn(
            id: turnID,
            model: model,
            options: generationOptions,
            toolAccess: projectPath == nil ? .none : agentMode.toolAccess,
            projectContext: projectPath.map {
                ProjectAgentContext(rootPath: $0, bookmarkData: bookmarkData)
            }
        )
        let instructions = PromptInstructions(
            modelName: PromptInstructions.name(of: model),
            mode: agentMode,
            toolAccess: turn.toolAccess,
            verifyEdits: verifyEdits && allowTerminalCommands,
            userRules: userRules
        )
        let contextPath = includeProjectContext ? projectPath : nil
        let includeGit = includeGitChanges && includeProjectContext
        let projectTokenLimit = projectContextTokenBudget
        let requiresLoadedModel = !autoLoadSelectedModel && model.provider != .api

        streamTask = Task { [weak self] in
            guard let self else {
                return
            }

            do {
                if requiresLoadedModel, await !self.engine.isLoaded(model) {
                    throw LLMEngineError.modelNeedsManualLoad(model.displayName)
                }

                // Off the main actor: this reads files, runs git, and may load web pages.
                let requestMessages = await Task.detached(priority: .userInitiated) {
                    await Self.makeRequestMessages(
                        chatMessages: chatMessages,
                        model: model,
                        options: turn.options,
                        instructions: instructions,
                        projectPath: projectPath,
                        contextPath: contextPath,
                        bookmarkData: bookmarkData,
                        projectTokenLimit: projectTokenLimit,
                        includeGit: includeGit
                    )
                }.value

                guard self.isCurrent(turnID) else {
                    return
                }

                var readyTurn = turn
                readyTurn.requestMessages = requestMessages
                try await self.runAgentLoop(readyTurn)
            } catch {
                self.endTurn(turnID, error: error)
            }
        }
    }

    private nonisolated static func makeRequestMessages(
        chatMessages: [LLMMessage],
        model: LLMModel,
        options: LLMGenerationOptions,
        instructions: PromptInstructions,
        projectPath: String?,
        contextPath: String?,
        bookmarkData: Data?,
        projectTokenLimit: Int,
        includeGit: Bool
    ) async -> [LLMMessage] {
        // Custom commands can contain @ mentions too.
        let mentionText = chatMessages.last { $0.role == .user }.map { message in
            let commands = (message.attachments ?? [])
                .filter { $0.kind == .command }
                .compactMap(\.textContent)

            // A command's instructions already include the text typed after it.
            return commands.isEmpty ? message.content : commands.joined(separator: "\n")
        } ?? ""

        // Characters, so this is about a quarter of the context window.
        let attachedContext = await MentionResolver.attachedContext(
            for: mentionText,
            projectPath: projectPath,
            bookmarkData: bookmarkData,
            characterBudget: min(100_000, model.workingContextLength)
        )

        var instructions = instructions

        if includeGit, let contextPath {
            instructions.gitSummary = GitClient.promptSummary(contextPath, bookmarkData: bookmarkData)
        }

        return ProjectContextBuilder.requestMessages(
            chatMessages: ConversationHistory.prepared(
                from: chatMessages,
                supportsImages: model.provider == .api
            ),
            projectPath: contextPath,
            bookmarkData: bookmarkData,
            intelligence: options.intelligence,
            projectTokenLimit: projectTokenLimit,
            inputTokenBudget: ConversationHistory.inputBudget(
                contextLength: model.workingContextLength,
                maxResponseTokens: options.maxTokens
            ),
            instructions: instructions,
            attachedContext: attachedContext
        )
    }

    /// Streams a reply and runs any tools it asks for, then repeats with the results until
    /// the model gives a final answer. Pauses when something needs the user's approval.
    private func runAgentLoop(_ startingTurn: AgentTurn) async throws {
        var turn = startingTurn

        while true {
            guard let assistantID = currentAssistantMessageID else {
                endTurn(turn.id)
                return
            }

            let (calls, providerReply) = try await streamReply(for: turn, into: assistantID)

            guard isCurrent(turn.id) else {
                return
            }

            guard !calls.isEmpty, let projectContext = turn.projectContext else {
                finishReply(assistantID)
                endTurn(turn.id)
                return
            }

            updateMessage(assistantID) { $0.toolCalls = calls }
            currentAssistantMessageID = nil
            refreshTodos()
            saveContext()

            var reply = assistantMessageForRequest(assistantID)
            reply.providerReply = providerReply
            turn.requestMessages.append(reply)

            guard let undecided = await runTools(calls, turn: &turn, projectContext: projectContext) else {
                return
            }

            saveContext()

            guard undecided.isEmpty else {
                pausedTurn = PausedTurn(turn: turn, undecided: Set(undecided.map(\.id)))
                pendingProposals = undecided
                requestAttention()
                return
            }

            guard prepareNextIteration(&turn) else {
                return
            }
        }
    }

    /// Adds the next reply, or ends the turn if the agent has reached its step limit.
    private func prepareNextIteration(_ turn: inout AgentTurn) -> Bool {
        turn.iteration += 1

        guard turn.iteration < maxToolLoopIterations else {
            notice = "The agent paused after \(maxToolLoopIterations) steps. Send “continue” to keep going."
            endTurn(turn.id)
            return false
        }

        appendAssistantPlaceholder()
        saveContext()
        return true
    }

    /// Streams one reply into the transcript. Returns the tools it asked for, along with
    /// anything the model needs back with their results.
    private func streamReply(
        for turn: AgentTurn,
        into assistantID: LLMMessage.ID
    ) async throws -> (calls: [ToolCallRequest], providerReply: ProviderReply?) {
        let request = ConversationHistory.fitted(
            turn.requestMessages,
            tokenBudget: ConversationHistory.inputBudget(
                contextLength: turn.model.workingContextLength,
                maxResponseTokens: turn.options.maxTokens
            )
        )

        let startDate = Date()
        var firstOutputDate: Date?
        var lastUpdate = Date.distantPast
        var pendingText = ""
        var pendingReasoning = ""
        var outputLength = 0
        var usage: TokenUsage?
        var calls: [ToolCallRequest] = []
        var providerReply: ProviderReply?

        func flush() {
            guard !pendingText.isEmpty || !pendingReasoning.isEmpty else {
                return
            }

            updateMessage(assistantID) { message in
                message.content += pendingText

                if !pendingReasoning.isEmpty {
                    message.reasoning = (message.reasoning ?? "") + pendingReasoning
                }
            }

            pendingText = ""
            pendingReasoning = ""
            lastUpdate = Date()
        }

        func flushIfDue() {
            if Date().timeIntervalSince(lastUpdate) >= Self.streamUpdateInterval {
                flush()
            }
        }

        let stream = await engine.streamChat(
            messages: request,
            model: turn.model,
            options: turn.options,
            toolAccess: turn.toolAccess
        )

        do {
            for try await event in stream {
                guard isCurrent(turn.id) else {
                    return ([], nil)
                }

                switch event {
                case .token(let token):
                    firstOutputDate = firstOutputDate ?? Date()
                    outputLength += token.utf8.count
                    pendingText += token
                    flushIfDue()

                case .reasoning(let text):
                    firstOutputDate = firstOutputDate ?? Date()
                    outputLength += text.utf8.count
                    pendingReasoning += text
                    flushIfDue()

                case .toolCallProgress(_, let name, let argumentsJSON):
                    firstOutputDate = firstOutputDate ?? Date()

                    // Reading the partial JSON gets slower as it grows, so limit how often.
                    if Date().timeIntervalSince(lastUpdate) >= Self.streamUpdateInterval {
                        flush()
                        updateLiveEditPreview(name: name, argumentsJSON: argumentsJSON, access: turn.toolAccess)
                        lastUpdate = Date()
                    }

                case .toolCalls(let toolCalls):
                    calls = toolCalls
                    outputLength += toolCalls.reduce(0) { $0 + $1.argumentsJSON.utf8.count }

                case .providerReply(let reply):
                    providerReply = reply

                case .usage(let newUsage):
                    usage = usage?.merging(newUsage) ?? newUsage

                case .reachedTokenLimit:
                    notice = "The reply reached its length limit and may be incomplete. Send “continue”, or raise Maximum reply length in Settings → Responses if your model allows more."

                case .completed:
                    break
                }
            }
        } catch {
            // Keep whatever arrived before the connection failed.
            if isCurrent(turn.id) {
                flush()
            }

            throw error
        }

        guard isCurrent(turn.id) else {
            return ([], nil)
        }

        flush()
        liveEditPreview = nil

        if let firstOutputDate {
            let reportedTokens = usage?.outputTokens.flatMap { $0 > 0 ? $0 : nil }

            generationStats[assistantID] = GenerationStats(
                outputTokens: reportedTokens ?? max(1, outputLength / 4),
                isEstimated: reportedTokens == nil,
                inputTokens: usage?.inputTokens,
                timeToFirstToken: firstOutputDate.timeIntervalSince(startDate),
                totalDuration: Date().timeIntervalSince(startDate)
            )
        }

        return (calls, providerReply)
    }

    /// Explains an empty reply, which would otherwise look like it's still loading.
    private func finishReply(_ assistantID: LLMMessage.ID) {
        currentAssistantMessageID = nil

        guard let message = messages.first(where: { $0.id == assistantID }) else {
            return
        }

        let parts = ReasoningText.split(message.content)

        guard parts.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }

        let didThink = parts.reasoning != nil || message.reasoning?.isEmpty == false

        turnError = didThink
            ? "The model finished thinking but didn't write an answer. Try again, choose a lower Intelligence, or raise Maximum reply length in Settings → Responses."
            : "The model returned an empty response."

        if !didThink, let index = messages.firstIndex(where: { $0.id == assistantID }) {
            removeMessages(from: index)
        }
    }

    /// Runs each tool in order. Returns the actions that need approval, or nil if the turn
    /// ended in the meantime.
    private func runTools(
        _ calls: [ToolCallRequest],
        turn: inout AgentTurn,
        projectContext: ProjectAgentContext
    ) async -> [PendingToolProposal]? {
        var undecided: [PendingToolProposal] = []

        // Use at most about a quarter of the context for any one result (characters ÷ 4 ≈
        // tokens), so a big read or search can't crowd out the conversation.
        let resultLimit = min(
            ProjectAgentTools.maxToolResultCharacters,
            max(2_000, turn.model.workingContextLength)
        )

        for call in calls {
            // Switching to Ask or Plan partway through takes effect right away. Switching the
            // other way doesn't give a read-only turn more access.
            let access = min(turn.toolAccess, agentMode.toolAccess)

            // Off the main actor: a project-wide search or a big file read can touch
            // thousands of files, which would freeze the UI.
            let result = await Task.detached(priority: .userInitiated) {
                ProjectAgentTools.execute(
                    name: call.name,
                    argumentsJSON: call.argumentsJSON,
                    toolCallID: call.id,
                    context: projectContext,
                    access: access,
                    maxResultCharacters: resultLimit
                )
            }.value

            guard isCurrent(turn.id) else {
                return nil
            }

            switch result {
            case .text(let text):
                addToolResult(text, callID: call.id, to: &turn)

            case .pendingEdit(let proposal):
                // If an earlier edit is still waiting for approval, this one may depend on
                // it, so it has to wait too.
                if agentMode.autoApplyEdits && undecided.isEmpty {
                    applyEdit(proposal, to: &turn)
                } else {
                    undecided.append(.edit(proposal))
                }

            case .pendingCommand(let proposal):
                guard allowTerminalCommands else {
                    addToolResult("Terminal commands are disabled in Settings.", callID: call.id, to: &turn)
                    continue
                }

                let decision = CommandPolicy.decision(
                    for: proposal.command,
                    mode: agentMode,
                    requireConfirmation: requireTerminalConfirmation,
                    allowlist: commandAllowlist
                )

                // Likewise, a command such as a build must wait for the edits before it.
                guard decision == .run, undecided.isEmpty else {
                    undecided.append(.command(proposal))
                    continue
                }

                let commandResult = await runCommand(
                    proposal.command,
                    timeout: proposal.timeout,
                    workingDirectoryPath: projectContext.rootPath,
                    bookmarkData: projectContext.bookmarkData
                )

                guard isCurrent(turn.id) else {
                    return nil
                }

                addToolResult(
                    terminalResultContent(commandResult, outputLimit: resultLimit),
                    callID: call.id,
                    to: &turn
                )
            }
        }

        return undecided
    }

    /// The assistant message as the model should see it again: without its thinking, and
    /// valid to send even if a call was cut off.
    private func assistantMessageForRequest(_ id: LLMMessage.ID) -> LLMMessage {
        let message = messages.first { $0.id == id } ?? LLMMessage(role: .assistant, content: "")
        return ConversationHistory.repaired([message]).first ?? message
    }

    private func updateLiveEditPreview(name: String?, argumentsJSON: String, access: AgentToolAccess) {
        guard access == .full else {
            return
        }

        let contentKey: String

        switch name {
        case "edit_file": contentKey = "content"
        case "str_replace": contentKey = "new_str"
        default: return
        }

        let path = ProjectAgentTools.partialStringValue(forKey: "path", inPartialJSON: argumentsJSON)
        let content = ProjectAgentTools.partialStringValue(forKey: contentKey, inPartialJSON: argumentsJSON) ?? ""
        liveEditPreview = LiveEditPreview(path: path, content: content)
    }

    // MARK: - Tool results

    private func addToolResult(
        _ text: String,
        callID: String,
        edit: AppliedFileEdit? = nil,
        to turn: inout AgentTurn
    ) {
        let toolMessage = LLMMessage(
            role: .tool,
            content: text,
            toolCallID: callID,
            toolName: toolName(forCallID: callID),
            // What really changed, which is what Review, Undo, and checkpoints rely on.
            diffOriginalContent: edit?.originalContent,
            diffProposedContent: edit?.newContent,
            diffPath: edit?.path
        )

        appendMessage(toolMessage)
        turn.requestMessages.append(toolMessage)
    }

    private func toolName(forCallID callID: String) -> String? {
        for message in messages.reversed() {
            if let call = message.toolCalls?.first(where: { $0.id == callID }) {
                return call.name
            }
        }

        return nil
    }

    private func applyEdit(_ proposal: ProjectFileEditProposal, to turn: inout AgentTurn) {
        guard var context = turn.projectContext else {
            return
        }

        let result = writeWithRecovery(context: &context) {
            ProjectAgentTools.applyEdit(proposal, context: $0)
        }
        // Later steps in this turn need the new folder permission too.
        turn.projectContext = context

        if case .applied(let edit) = result {
            addToolResult(result.message, callID: proposal.toolCallID, edit: edit, to: &turn)
        } else {
            addToolResult(result.message, callID: proposal.toolCallID, to: &turn)
        }
    }

    /// Writes to the project. If the folder's saved permission is read-only (from before the
    /// app could write files), asks for access once and tries again.
    private func writeWithRecovery(
        context: inout ProjectAgentContext,
        _ write: (ProjectAgentContext) -> ProjectAgentTools.EditWriteResult
    ) -> ProjectAgentTools.EditWriteResult {
        let result = write(context)

        guard case .permissionDenied = result else {
            return result
        }

        guard let freshContext = reauthorize(context) else {
            return .failure("The edit was not saved: Mayu Echo needs write access to this folder. Re-add the project folder in the sidebar to grant access, then try again.")
        }

        context = freshContext
        return write(freshContext)
    }

    private func reauthorize(_ context: ProjectAgentContext) -> ProjectAgentContext? {
        guard let bookmark = ProjectFolderAccess.reauthorize(projectPath: context.rootPath) else {
            return nil
        }

        persistRefreshedBookmark(bookmark, projectPath: context.rootPath)
        return ProjectAgentContext(rootPath: context.rootPath, bookmarkData: bookmark)
    }

    /// Restores a previously applied edit by writing the captured "before" content back to
    /// disk. Creating a file has no before-state, so undoing that is refused rather than
    /// silently writing an empty file. Also refused if the file has changed since, because
    /// undoing would discard those newer changes.
    @discardableResult
    func undoEdit(_ message: LLMMessage) -> Bool {
        guard let path = message.diffPath,
              let original = message.diffOriginalContent,
              let projectPath = activeProjectPath else {
            return false
        }

        var context = ProjectAgentContext(rootPath: projectPath, bookmarkData: activeProjectBookmarkData)
        let restoreProposal = ProjectFileEditProposal(
            id: UUID(),
            path: path,
            originalContent: message.diffProposedContent,
            proposedContent: original,
            toolCallID: message.toolCallID ?? UUID().uuidString
        )
        let result = writeWithRecovery(context: &context) {
            ProjectAgentTools.applyEdit(restoreProposal, context: $0)
        }

        switch result {
        case .applied:
            // Mark the row as reverted so it stops offering undo and reads correctly in history.
            updateMessage(message.id) { message in
                message.content = "The user undid this change. The file was restored to its previous contents."
                message.diffOriginalContent = nil
                message.diffProposedContent = nil
                message.diffPath = nil
            }
            saveContext()
            return true

        case .conflict:
            notice = "\((path as NSString).lastPathComponent) has changed since this edit, so it wasn't undone. Undo the newer edits first."
            return false

        case .permissionDenied, .failure:
            notice = result.message
            return false
        }
    }

    /// Stores a freshly minted read-write bookmark on every chat/project row that points at
    /// this folder, so later edits (and future chats) use the read-write bookmark.
    private func persistRefreshedBookmark(_ bookmark: Data, projectPath: String) {
        activeItem?.projectBookmarkData = bookmark

        if let modelContext {
            let descriptor = FetchDescriptor<Item>()
            if let items = try? modelContext.fetch(descriptor) {
                for item in items where item.projectPath == projectPath || item.parentProjectPath == projectPath {
                    item.projectBookmarkData = bookmark
                }
            }
        }

        saveContext()
    }

    // MARK: - Approvals

    /// Approves a proposed edit or command. The agent continues once everything it proposed
    /// has been decided.
    func approve(_ proposal: PendingToolProposal) {
        decide([proposal], approved: true)
    }

    /// Rejects a proposed edit or command. Nothing happens, and the model is told so.
    func reject(_ proposal: PendingToolProposal) {
        decide([proposal], approved: false)
    }

    /// Decides every pending edit at once. Commands are left out on purpose: each one should
    /// be read before it runs.
    func decideAllEdits(approved: Bool) {
        decide(pendingProposals.filter(\.isEdit), approved: approved)
    }

    private func decide(_ proposals: [PendingToolProposal], approved: Bool) {
        let ids = Set(proposals.map(\.id))
        let batch = pendingProposals.filter { ids.contains($0.id) }

        guard let turnID = pausedTurn?.turn.id, !batch.isEmpty else {
            return
        }

        // Remove these right away so a double-click can't approve something twice.
        pendingProposals.removeAll { ids.contains($0.id) }

        // Apply decisions one at a time, in the order they were made. A build approved after
        // an edit has to see that edit.
        let previousTask = approvalTasks.last

        approvalTasks.append(Task { [weak self] in
            await previousTask?.value

            for proposal in batch {
                guard let self, self.isCurrent(turnID) else {
                    return
                }

                await self.apply(proposal, approved: approved, turnID: turnID)
            }

            self?.resumeIfDecided(turnID)
        })
    }

    private func apply(_ proposal: PendingToolProposal, approved: Bool, turnID: UUID) async {
        guard var paused = pausedTurn else {
            return
        }

        switch proposal {
        case .edit(let edit):
            if approved {
                applyEdit(edit, to: &paused.turn)
            } else {
                addToolResult(
                    "\(ToolOutcome.rejectedPrefix) this change. The file was not modified.",
                    callID: edit.toolCallID,
                    to: &paused.turn
                )
            }

        case .command(let command):
            if approved {
                let result = await runCommand(
                    command.command,
                    timeout: command.timeout,
                    workingDirectoryPath: paused.turn.projectContext?.rootPath,
                    bookmarkData: paused.turn.projectContext?.bookmarkData
                )

                // Stopped or switched chats while the command was running.
                guard isCurrent(turnID) else {
                    return
                }

                let limit = min(
                    ProjectAgentTools.maxToolResultCharacters,
                    max(2_000, paused.turn.model.workingContextLength)
                )
                addToolResult(
                    terminalResultContent(result, outputLimit: limit),
                    callID: command.toolCallID,
                    to: &paused.turn
                )
            } else {
                addToolResult(
                    "\(ToolOutcome.rejectedPrefix) running this command.",
                    callID: command.toolCallID,
                    to: &paused.turn
                )
            }
        }

        paused.undecided.remove(proposal.id)
        pausedTurn = paused
        saveContext()
    }

    private func resumeIfDecided(_ turnID: UUID) {
        guard isCurrent(turnID), let paused = pausedTurn, paused.undecided.isEmpty else {
            return
        }

        var turn = paused.turn
        pausedTurn = nil
        approvalTasks = []

        guard prepareNextIteration(&turn) else {
            return
        }

        let resumedTurn = turn

        streamTask = Task { [weak self] in
            do {
                try await self?.runAgentLoop(resumedTurn)
            } catch {
                self?.endTurn(turnID, error: error)
            }
        }
    }

    // MARK: - Checkpoints

    /// Whether the agent edited files in response to this message. If so, the safe way to
    /// change or redo it is to restore its checkpoint, which also undoes those edits.
    func hasFileEdits(after messageID: LLMMessage.ID) -> Bool {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else {
            return false
        }

        return messages[index...].contains { $0.diffProposedContent != nil }
    }

    /// Works out what going back to just before a message would do. Changes nothing.
    func checkpointPreview(for messageID: LLMMessage.ID) -> CheckpointPreview? {
        guard !isGenerating,
              let index = messages.firstIndex(where: { $0.id == messageID && $0.role == .user }) else {
            return nil
        }

        let undone = messages[index...]
        let restorations = CheckpointPlanner.restorations(undoing: undone)
        let restorable: Set<FileRestoration>

        if let projectPath = activeProjectPath {
            let context = ProjectAgentContext(rootPath: projectPath, bookmarkData: activeProjectBookmarkData)
            restorable = Set(restorations.filter { ProjectAgentTools.canRestore($0, context: context) })
        } else {
            restorable = []
        }

        return CheckpointPreview(
            messageID: messageID,
            restorable: restorations.filter(restorable.contains),
            conflicts: restorations.filter { !restorable.contains($0) },
            ranCommands: CheckpointPlanner.ranCommands(in: undone)
        )
    }

    /// Restores files and removes the message and everything after it.
    ///
    /// - Returns: The removed message, so its text can go back in the composer. Nil if
    ///   something couldn't be restored; the conversation is then kept, because it holds the
    ///   only record of those edits.
    func restoreCheckpoint(_ preview: CheckpointPreview) -> LLMMessage? {
        guard !isGenerating,
              let index = messages.firstIndex(where: { $0.id == preview.messageID }) else {
            return nil
        }

        var restoredCount = 0
        var skipped = preview.conflicts.map(\.path)

        if let projectPath = activeProjectPath {
            var context = ProjectAgentContext(rootPath: projectPath, bookmarkData: activeProjectBookmarkData)

            for restoration in preview.restorable {
                var result = ProjectAgentTools.restore(restoration, context: context)

                if result == .permissionDenied, let freshContext = reauthorize(context) {
                    context = freshContext
                    result = ProjectAgentTools.restore(restoration, context: context)
                }

                let name = (restoration.path as NSString).lastPathComponent

                switch result {
                case .restored:
                    restoredCount += 1
                case .skipped:
                    skipped.append(restoration.path)
                case .permissionDenied:
                    notice = "Couldn't restore \(name) because Mayu Echo can't write to this folder. The chat was kept."
                    return nil
                case .failed(let reason):
                    notice = "Couldn't restore \(name): \(reason) The chat was kept."
                    return nil
                }
            }
        }

        let removedMessage = messages[index]
        removeMessages(from: index)
        turnError = nil
        activeItem?.timestamp = Date()
        saveContext()

        var summary = restoredCount == 0
            ? "Restored the chat."
            : "Restored the chat and \(restoredCount) file\(restoredCount == 1 ? "" : "s")."

        if !skipped.isEmpty {
            let names = skipped.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
            summary += " Left alone because they changed outside the agent: \(names)."
        }

        notice = summary
        return removedMessage
    }

    // MARK: - Compacting

    /// Summarizes the conversation to free up context. The full transcript stays visible, but
    /// later requests send the summary in place of everything before it.
    func compactConversation() {
        guard !isGenerating else {
            return
        }

        let transcript = messages
        let activeMessages = ConversationHistory.activeMessages(in: transcript)

        guard activeMessages.contains(where: { $0.role == .assistant }) else {
            notice = "There's nothing to summarize yet."
            return
        }

        let turnID = beginTurn()
        isCompacting = true

        let model = selectedModel
        var options = generationOptions

        // A summary doesn't need much thinking, and the conversation can be very long.
        if options.intelligence.effort > .medium {
            options.intelligence = .medium
        }

        let request = ConversationHistory.summaryRequest(
            for: transcript,
            tokenBudget: ConversationHistory.inputBudget(
                contextLength: model.workingContextLength,
                maxResponseTokens: options.maxTokens
            )
        )

        streamTask = Task { [weak self] in
            do {
                guard let summary = try await self?.generateText(request, model: model, options: options),
                      let self, self.isCurrent(turnID) else {
                    return
                }

                self.appendMessage(LLMMessage(
                    role: .system,
                    content: summary,
                    toolName: ConversationHistory.summaryMarker
                ))
                self.endTurn(turnID)
            } catch {
                self?.endTurn(turnID, error: error)
            }
        }
    }

    // MARK: - Commit messages

    /// Writes a commit message for a diff, using the selected model.
    func generateCommitMessage(for diff: String) async throws -> String {
        // Engines run one request at a time, so this would stop the agent.
        guard !isGenerating else {
            throw LLMEngineError.busy
        }

        let trimmedDiff = diff.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedDiff.isEmpty else {
            throw LLMEngineError.nothingToDescribe
        }

        let model = selectedModel
        var options = generationOptions
        // Short, but with room for any thinking. If that used up the whole limit, there'd be
        // no message.
        options.intelligence = .low
        options.maxTokens = min(options.maxTokens, options.intelligence.generationPreset.maxTokens)

        let limit = ConversationHistory.inputBudget(
            contextLength: model.workingContextLength,
            maxResponseTokens: options.maxTokens
        ) * 2

        let text = try await generateText([
            LLMMessage(role: .system, content: """
            Write a git commit message for the diff the user sends. Start with a summary line of at most 72 characters, in the imperative mood ("Add", not "Added"). If the change needs explaining, add a blank line and a short body about what changed and why. Describe only what's in the diff. Reply with only the commit message: no quotes, code fences, or commentary.
            """),
            LLMMessage(role: .user, content: "Diff:\n\n\(trimmedDiff.prefix(limit))")
        ], model: model, options: options)

        return Self.cleanedCommitMessage(text)
    }

    /// Removes the code fence or quotes that models often add anyway.
    nonisolated static func cleanedCommitMessage(_ text: String) -> String {
        var lines = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")

        if lines.first?.hasPrefix("```") == true {
            lines.removeFirst()

            if lines.last?.hasPrefix("```") == true {
                lines.removeLast()
            }
        }

        let message = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)

        if message.count > 1, message.hasPrefix("\""), message.hasSuffix("\"") {
            return String(message.dropFirst().dropLast())
        }

        return message
    }

    /// Runs a one-off request that isn't part of the conversation.
    private func generateText(
        _ messages: [LLMMessage],
        model: LLMModel,
        options: LLMGenerationOptions
    ) async throws -> String {
        let stream = await engine.streamChat(
            messages: messages,
            model: model,
            options: options,
            toolAccess: .none
        )
        var text = ""

        for try await event in stream {
            if case .token(let token) = event {
                text += token
            }
        }

        try Task.checkCancellation()

        let answer = ReasoningText.split(text).answer.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !answer.isEmpty else {
            throw LLMEngineError.emptyResponse
        }

        return answer
    }

    // MARK: - Stopping

    /// Stops everything: generation, running commands, and actions waiting for approval.
    /// Queued messages are kept but not sent.
    func cancel() {
        currentTurnID = nil
        streamTask?.cancel()
        streamTask = nil
        approvalTasks.forEach { $0.cancel() }
        approvalTasks = []
        pausedTurn = nil
        pendingProposals = []
        liveEditPreview = nil
        liveCommand = nil
        isCompacting = false

        // Only when there's something to stop. This runs on every chat switch, and would
        // otherwise end a commit message that's still being written.
        if isGenerating {
            Task {
                await engine.cancel()
            }
        }

        cleanupEmptyAssistantPlaceholder()
        resolveInterruptedToolCalls()
        isGenerating = false
        saveContext()
    }

    /// Records a result for any tool call that never got one. Without it, the call would
    /// appear to be running forever.
    private func resolveInterruptedToolCalls() {
        // Once the user has moved on, a result added here would be out of order. Requests
        // repair that case themselves (see `ConversationHistory`).
        guard let index = messages.lastIndex(where: { $0.role == .assistant }),
              let calls = messages[index].toolCalls,
              !messages[index...].contains(where: { $0.role == .user }) else {
            return
        }

        let resolved = Set(messages[index...].compactMap(\.toolCallID))

        for call in calls where !resolved.contains(call.id) {
            appendMessage(LLMMessage(
                role: .tool,
                content: ToolOutcome.cancelledMessage,
                toolCallID: call.id,
                toolName: call.name
            ))
        }
    }

    /// Loads the project's custom commands, which may have changed on disk.
    func refreshSlashCommands() {
        let projectPath = activeProjectPath
        let bookmarkData = activeProjectBookmarkData

        slashCommandTask?.cancel()
        slashCommandTask = Task { [weak self] in
            let commands = await Task.detached(priority: .utility) {
                SlashCommandCatalog.commands(projectPath: projectPath, bookmarkData: bookmarkData)
            }.value

            if !Task.isCancelled, let self, self.slashCommands != commands {
                self.slashCommands = commands
            }
        }
    }

    /// Refreshes only the available-model *list*. It deliberately never mutates
    /// `selectedModel`: the selection is owned solely by `apply(settings:)` (settings-driven)
    /// and the composer's picker (user-driven). Reassigning the selection here — especially
    /// from the async completion below — used to race with an in-flight provider switch and
    /// bounce the engine back to its previous value.
    func refreshAvailableModels() {
        // Right away, the catalog's current list (so a model or connection just added can be
        // selected), keeping what's already known about each model's files. Checking the files
        // reads from disk, so the engines do it below, off the main thread.
        let known = Dictionary(availableModels.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let catalogModels = LLMModelCatalog.allModels.map { known[$0.id] ?? $0 }
        if catalogModels != availableModels {
            availableModels = catalogModels
        }

        modelRefreshTask?.cancel()
        modelRefreshTask = Task { [weak self, engine] in
            guard let providerModels = try? await engine.availableModels(),
                  !Task.isCancelled,
                  let self else {
                return
            }

            // The engines resolved every local model; the catalog fills in anything they left
            // out (API models need no resolving).
            let mergedModels = LLMModelCatalog.mergedModels(
                defaults: providerModels,
                custom: LLMModelCatalog.allModels
            )

            if mergedModels != availableModels {
                availableModels = mergedModels
            }
        }
    }

    func apply(settings: AppSettings) {
        refreshAvailableModels()
        if generationOptions != settings.generationOptions {
            generationOptions = settings.generationOptions
        }
        includeProjectContext = settings.includeProjectContext
        includeGitChanges = settings.includeGitChanges
        projectContextTokenBudget = settings.contextTokenBudget
        allowTerminalCommands = settings.allowTerminalCommands
        requireTerminalConfirmation = settings.requireTerminalConfirmation
        commandAllowlist = settings.commandAllowlist
        verifyEdits = settings.verifyEditsByBuilding
        userRules = settings.userRules
        notifyWhenFinished = settings.notifyWhenFinished
        keepModelLoaded = settings.keepModelLoaded
        autoLoadSelectedModel = settings.autoLoadSelectedModel

        if agentMode != settings.agentMode {
            agentMode = settings.agentMode
        }

        if let model = settings.selectedModel(in: availableModels), model != selectedModel {
            selectedModel = model
        }
    }

    // MARK: - Transcript

    private func appendMessage(_ message: LLMMessage) {
        messages.append(message)
        persist(message)
    }

    private func appendAssistantPlaceholder() {
        let placeholder = LLMMessage(role: .assistant, content: "")
        appendMessage(placeholder)
        currentAssistantMessageID = placeholder.id
    }

    /// Changes a message both on screen and in storage.
    private func updateMessage(_ id: LLMMessage.ID, _ change: (inout LLMMessage) -> Void) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else {
            return
        }

        let before = messages[index]
        var message = before
        change(&message)
        messages[index] = message

        guard let record = persistedMessages[id] else {
            return
        }

        // Streaming only changes the text, many times a second. Don't re-encode the rest.
        var textOnly = before
        textOnly.content = message.content
        textOnly.reasoning = message.reasoning

        if textOnly == message {
            record.content = message.content
            record.reasoning = message.reasoning
        } else {
            record.update(from: message)
        }
    }

    private func removeMessages(from index: Int) {
        guard index < messages.endIndex else {
            return
        }

        for message in messages[index...] {
            generationStats[message.id] = nil

            if let record = persistedMessages.removeValue(forKey: message.id) {
                modelContext?.delete(record)
            }
        }

        messages.removeSubrange(index...)
        refreshTodos()
    }

    private func refreshTodos() {
        let latest = AgentTodoList.latest(in: messages)

        if todos != latest {
            todos = latest
        }
    }

    private func cleanupEmptyAssistantPlaceholder() {
        guard let messageID = currentAssistantMessageID else {
            return
        }

        currentAssistantMessageID = nil

        guard let index = messages.firstIndex(where: { $0.id == messageID }),
              messages[index].content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              messages[index].toolCalls?.isEmpty ?? true else {
            return
        }

        messages.remove(at: index)

        if let record = persistedMessages.removeValue(forKey: messageID) {
            modelContext?.delete(record)
        }
    }

    private func loadSavedMessages() {
        guard let activeItem else {
            messages = []
            persistedMessages = [:]
            refreshTodos()
            return
        }

        let records = savedMessageRecords(for: activeItem)

        messages = records.map(\.message)
        persistedMessages = Dictionary(
            records.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        refreshTodos()
    }

    private func savedMessageRecords(for item: Item) -> [ChatMessageRecord] {
        if let modelContext {
            do {
                // Only this chat's messages. Fetching every message and filtering here loaded
                // the whole history, including every edit's file contents, on each chat switch.
                let itemID = item.persistentModelID
                let descriptor = FetchDescriptor<ChatMessageRecord>(
                    predicate: #Predicate { $0.chat?.persistentModelID == itemID },
                    sortBy: [SortDescriptor(\ChatMessageRecord.createdAt)]
                )
                let fetchedRecords = try modelContext.fetch(descriptor)

                if !fetchedRecords.isEmpty {
                    return fetchedRecords
                }
            } catch {
                assertionFailure("Failed to fetch chat messages: \(error.localizedDescription)")
            }
        }

        return item.messages.sorted { lhs, rhs in
            lhs.createdAt < rhs.createdAt
        }
    }

    private func persist(_ message: LLMMessage) {
        guard let modelContext, let activeItem else {
            return
        }

        let record = ChatMessageRecord(message: message, chat: activeItem)
        modelContext.insert(record)
        persistedMessages[message.id] = record
    }

    private func updateActiveChatMetadata(with prompt: String) {
        guard let activeItem else {
            return
        }

        activeItem.timestamp = Date()

        if activeItem.title.hasPrefix("New chat") {
            activeItem.title = titlePreview(from: prompt)
        }
    }

    private func titlePreview(from prompt: String) -> String {
        let singleLinePrompt = prompt
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard singleLinePrompt.count > 48 else {
            return singleLinePrompt
        }

        let endIndex = singleLinePrompt.index(singleLinePrompt.startIndex, offsetBy: 48)
        return String(singleLinePrompt[..<endIndex]).trimmingCharacters(in: .whitespaces) + "..."
    }

    private var activeProjectPath: String? {
        if activeItem?.isProject == true {
            return activeItem?.projectPath
        }

        return activeItem?.parentProjectPath
    }

    private var activeProjectBookmarkData: Data? {
        activeItem?.projectBookmarkData
    }

    private func saveContext() {
        do {
            try modelContext?.save()
        } catch {
            assertionFailure("Failed to save chat messages: \(error.localizedDescription)")
        }
    }

    private static func resolvedModel(_ model: LLMModel, downloader: HuggingFaceModelDownloader) -> LLMModel {
        switch model.provider {
        case .mlx:
            return downloader.modelWithLocalStatus(model)
        case .llamaCpp:
            return downloader.ggufModelWithLocalStatus(model)
        case .api:
            return model
        }
    }
}

/// The last part of a running command's output. Written by a background queue and read by
/// the view.
private nonisolated final class OutputTail: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = ""
    private static let limit = 4_000

    func append(_ text: String) {
        lock.withLock {
            buffer += text

            if buffer.utf8.count > Self.limit * 4 {
                buffer = String(buffer.suffix(Self.limit))
            }
        }
    }

    var text: String {
        lock.withLock { String(buffer.suffix(Self.limit)) }
    }
}
