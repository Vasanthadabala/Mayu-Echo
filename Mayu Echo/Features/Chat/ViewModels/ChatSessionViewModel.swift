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
    /// Lowered only when a long reply keeps dropping (see `NetworkRetry`).
    var options: LLMGenerationOptions
    let toolAccess: AgentToolAccess
    var projectContext: ProjectAgentContext?
    /// The connection that draws pictures for `generate_image`, or nil if it isn't offered.
    var imageConnection: APIProviderConfig?
    /// The full request so far, including each tool call and its result. It's shortened to
    /// fit the context window only when sent, so nothing is lost for good.
    var requestMessages: [LLMMessage] = []
    var iteration = 0
    /// What each step asked for, to notice an agent that keeps making the same request.
    var stepSignatures: [String] = []
    /// How many times the agent was asked to carry on after stopping short.
    var nudges = 0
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
        let startedAt = Date()
        var output = ""
    }

    @Published private(set) var messages: [LLMMessage] = []
    @Published private(set) var isGenerating = false
    @Published private(set) var isCompacting = false
    @Published private(set) var availableModels: [LLMModel]
    @Published var selectedModel: LLMModel
    @Published var generationOptions = LLMGenerationOptions()
    /// The system prompt and tools of this chat's last request, for the Context section of
    /// its details. Nil until a message is sent.
    @Published private(set) var requestOverhead: RequestOverhead?
    /// What the agent may do, and how much it does without asking.
    @Published var agentMode: AgentMode = .manual {
        didSet {
            if !agentMode.isReadOnly {
                lastExecutionMode = agentMode
            }

            // Each chat keeps its own mode, including when the agent changes it, like after
            // a plan.
            if let activeItem, activeItem.agentMode != agentMode.rawValue {
                activeItem.agentMode = agentMode.rawValue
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
    /// The running turn's time and output so far. Nil when nothing is running.
    @Published private(set) var turnProgress: TurnProgress?
    /// Helper agents working for this chat's agent right now, for the Tasks panel.
    @Published private(set) var subAgents: [SubAgentStatus] = []
    /// Characters streamed in this turn, for `turnProgress`.
    private var turnOutputCharacters = 0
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
    private var projectContextTokenBudget = AppSettings.defaultProjectOverviewSize
    /// Whether to summarize earlier messages when the chat nearly fills the context window.
    private var autoCompact = true
    /// Whether the agent may run helper agents for big jobs.
    private var allowParallelAgents = true
    private var allowTerminalCommands = true
    private var allowWebAccess = true
    private var requireTerminalConfirmation = true
    private var commandAllowlist: [String] = []
    private var verifyEdits = true
    private var userRules = ""
    private var notifyWhenFinished = true
    private var showNotifications = false
    private var playSoundWhenDone = false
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
    private let maxToolLoopIterations = AgentLoopGuard.stepLimit
    /// A smaller request budget after a big request dropped, kept for the rest of that turn
    /// so each later step doesn't fail the same way first.
    private var reducedTokenBudget: (turnID: UUID, budget: Int)?
    /// How often streamed text is added to the transcript. Updating on every token would
    /// redraw the conversation hundreds of times a second.
    private static let streamUpdateInterval: TimeInterval = 0.05

    /// - Parameter models: The models with their files already checked, if known. Otherwise
    ///   each model's files are read from disk.
    init(
        engine: LocalAIEngineRouter? = nil,
        downloader: HuggingFaceModelDownloader? = nil,
        models: [LLMModel]? = nil
    ) {
        let resolvedModels: [LLMModel]

        if let models, !models.isEmpty {
            resolvedModels = models
        } else {
            let resolvedDownloader = downloader ?? HuggingFaceModelDownloader()
            resolvedModels = LLMModelCatalog.allModels.map {
                Self.resolvedModel($0, downloader: resolvedDownloader)
            }
        }

        self.engine = engine ?? LocalAIEngineRouter.shared
        self.availableModels = resolvedModels
        self.selectedModel = resolvedModels.first ?? LLMModel.qwen35_9B4Bit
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
        requestOverhead = nil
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
        let prompt = LLMMessage(
            role: .user,
            content: text,
            attachments: attachments.isEmpty ? nil : attachments
        )
        appendMessage(prompt)
        updateActiveChatMetadata(with: text.isEmpty ? attachments.first?.name ?? "" : text)

        if needsAutoCompaction {
            compactThenReply(to: prompt)
        } else {
            streamAssistantResponse()
        }
    }

    /// Whether the chat is so full that earlier messages should be summarized before the
    /// reply, instead of being left out.
    private var needsAutoCompaction: Bool {
        guard autoCompact else {
            return false
        }

        let overhead = (requestOverhead?.instructions ?? 0) + (requestOverhead?.tools ?? 0)

        return AutoCompact.isNeeded(
            transcript: messages,
            overheadTokens: overhead,
            inputBudget: ConversationHistory.inputBudget(
                contextLength: selectedModel.workingContextLength,
                maxResponseTokens: generationOptions.maxTokens
            )
        )
    }

    /// Summarizes everything before `prompt`, then replies to it. The message shows at once,
    /// and the summary goes in just above it.
    private func compactThenReply(to prompt: LLMMessage) {
        let turnID = beginTurn()
        isCompacting = true
        let earlier = Array(messages.prefix { $0.id != prompt.id })

        streamTask = Task { [weak self] in
            let summary: Result<String, Error>

            do {
                guard let text = try await self?.summary(of: earlier) else {
                    return
                }

                summary = .success(text)
            } catch {
                summary = .failure(error)
            }

            // Stopping ends the turn by itself.
            guard let self, self.isCurrent(turnID) else {
                return
            }

            switch summary {
            case .success(let text):
                self.insertSummary(text, before: prompt)
            case .failure:
                // The reply can still go ahead. Its request just leaves out the oldest
                // messages, as it would without summaries.
                self.notice = "Couldn’t summarize the earlier messages, so the oldest are left out."
            }

            self.isCompacting = false
            self.streamAssistantResponse()
        }
    }

    private func insertSummary(_ summary: String, before prompt: LLMMessage) {
        let message = LLMMessage(
            role: .system,
            content: summary,
            // Saved messages are put in order by when they were written.
            createdAt: prompt.createdAt.addingTimeInterval(-0.001),
            toolName: ConversationHistory.summaryMarker
        )
        let index = messages.firstIndex { $0.id == prompt.id } ?? messages.endIndex

        messages.insert(message, at: index)
        persist(message)
        saveContext()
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
        turnOutputCharacters = 0
        turnProgress = TurnProgress(startedAt: Date())
        return turnID
    }

    /// Adds streamed text to the turn's running total, at the pace the screen updates.
    private func countOutput(_ characters: Int) {
        guard characters > 0, turnProgress != nil else {
            return
        }

        turnOutputCharacters += characters
        // About four characters a token, the same estimate used for the context window.
        turnProgress?.outputTokens = max(1, turnOutputCharacters / 4)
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
        turnProgress = nil
        approvalTasks = []
        liveEditPreview = nil
        isGenerating = false
        isCompacting = false
        cleanupEmptyAssistantPlaceholder()
        resolveInterruptedToolCalls()
        refreshTodos()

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
            requestAttention(turnError == nil ? .finished : .failed)
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// Lets the user know, in the ways they chose, while the app is in the background.
    private func requestAttention(_ reason: AttentionAlert.Reason) {
        guard !NSApp.isActive else {
            return
        }

        if notifyWhenFinished {
            NSApp.requestUserAttention(.informationalRequest)
        }

        if playSoundWhenDone {
            AttentionAlert.playSound()
        }

        if showNotifications {
            AttentionAlert.post(reason, chatTitle: activeItem?.title)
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
        let connections = APIProviderCatalog.all()
        let imageConnection = ImageGeneration.connection(in: connections)
        var options = generationOptions
        options.canGenerateImages = imageConnection != nil
        // Searches go to Google through a Gemini API or Vertex AI connection, so without one
        // the web isn't offered.
        options.canBrowseWeb = allowWebAccess && WebAccess.searchConnection(in: connections) != nil
        // Helpers need a project to read, and an API model, which can write several replies
        // at once. A model on this Mac writes one at a time, so they'd only take turns.
        options.canRunAgents = allowParallelAgents && model.provider == .api && projectPath != nil
            && agentMode.toolAccess.allowsTools
        // Tool-calling works for every engine: the API engines use native tool schemas,
        // while local MLX/llama.cpp use the prompt-based LocalToolProtocol.
        let turn = AgentTurn(
            id: turnID,
            model: model,
            options: options,
            toolAccess: projectPath == nil ? .none : agentMode.toolAccess,
            projectContext: projectPath.map {
                ProjectAgentContext(rootPath: $0, bookmarkData: bookmarkData)
            },
            imageConnection: imageConnection
        )
        let instructions = PromptInstructions(
            modelName: PromptInstructions.name(of: model),
            mode: agentMode,
            toolAccess: turn.toolAccess,
            verifyEdits: verifyEdits && allowTerminalCommands,
            userRules: userRules,
            canGenerateImages: imageConnection != nil,
            canBrowseWeb: options.canBrowseWeb,
            canRunAgents: options.canRunAgents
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
                self.requestOverhead = RequestOverhead.of(
                    requestMessages: requestMessages,
                    toolAccess: turn.toolAccess,
                    images: turn.options.canGenerateImages,
                    web: turn.options.canBrowseWeb,
                    agents: turn.options.canRunAgents
                )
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

            let (calls, providerReply) = try await streamReplyRetrying(for: turn, into: assistantID)

            guard isCurrent(turn.id) else {
                return
            }

            // Without a project, the only tool is drawing pictures.
            guard !calls.isEmpty,
                  turn.projectContext != nil || turn.imageConnection != nil || turn.options.canBrowseWeb else {
                // A reply that stops just before its next step would end the turn with the
                // job half done, so the agent is asked to carry on.
                if calls.isEmpty, turn.projectContext != nil, turn.toolAccess.allowsTools,
                   turn.nudges < UnfinishedReply.maximumNudges,
                   let reply = messages.first(where: { $0.id == assistantID }),
                   let nudge = UnfinishedReply.nudge(for: reply.content) {
                    turn.nudges += 1
                    currentAssistantMessageID = nil
                    saveContext()

                    // Only the request has the nudge. The chat shows the reply as it was.
                    turn.requestMessages.append(assistantMessageForRequest(assistantID))
                    turn.requestMessages.append(LLMMessage(role: .user, content: nudge))

                    guard prepareNextIteration(&turn) else {
                        return
                    }

                    continue
                }

                finishReply(assistantID)
                endTurn(turn.id)
                return
            }

            turn.stepSignatures.append(AgentLoopGuard.signature(of: calls))

            guard !AgentLoopGuard.isStuck(turn.stepSignatures) else {
                notice = "The agent made the same request \(AgentLoopGuard.repeatLimit) times in a row, so it stopped. Send a message to point it another way, or “continue” to let it try again."
                // Ending the turn removes the reply if it was only those requests.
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

            guard let undecided = await runTools(calls, turn: &turn) else {
                return
            }

            saveContext()

            guard undecided.isEmpty else {
                pausedTurn = PausedTurn(turn: turn, undecided: Set(undecided.map(\.id)))
                pendingProposals = undecided
                requestAttention(.needsApproval)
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

    /// Streams one reply, and tries it again if the connection drops, as Try Again would.
    /// What arrived before the drop is replaced by the new reply.
    private func streamReplyRetrying(
        for turn: AgentTurn,
        into assistantID: LLMMessage.ID
    ) async throws -> (calls: [ToolCallRequest], providerReply: ProviderReply?) {
        var retries = 0
        var tokenBudget = ConversationHistory.inputBudget(
            contextLength: turn.model.workingContextLength,
            maxResponseTokens: turn.options.maxTokens
        )

        if let reduced = reducedTokenBudget, reduced.turnID == turn.id {
            tokenBudget = min(tokenBudget, reduced.budget)
        }

        var attempt = turn

        while true {
            let attemptStart = Date()

            do {
                let reply = try await streamReply(for: attempt, into: assistantID, tokenBudget: tokenBudget)

                if retries > 0, notice?.hasPrefix(Self.retryNoticePrefix) == true {
                    notice = nil
                }

                return reply
            } catch where NetworkRetry.isTransient(error) && retries < NetworkRetry.maximumRetries && isCurrent(turn.id) {
                retries += 1

                // A big request can keep the model quiet until the server gives up, so the
                // next try sends less of the earlier conversation. The chat keeps all of it.
                let sent = ConversationHistory.estimatedTokens(
                    in: ConversationHistory.fitted(turn.requestMessages, tokenBudget: tokenBudget)
                )

                // A reply that thought for minutes before it dropped would likely drop again,
                // so the next try thinks less.
                let lowered = attempt.model.provider == .api
                    ? NetworkRetry.reducedIntelligence(attempt.options.intelligence, afterAttemptOf: Date().timeIntervalSince(attemptStart))
                    : nil

                if let smaller = NetworkRetry.reducedBudget(afterSending: sent) {
                    tokenBudget = smaller
                    reducedTokenBudget = (turn.id, smaller)
                    notice = "\(Self.retryNoticePrefix) Trying again with less of the earlier conversation (\(retries) of \(NetworkRetry.maximumRetries))…"
                } else if let lowered {
                    attempt.options.applyIntelligencePreset(lowered)
                    notice = "\(Self.retryNoticePrefix) Trying again with \(lowered.rawValue) Intelligence, so it doesn’t think as long (\(retries) of \(NetworkRetry.maximumRetries))…"
                } else {
                    notice = "\(Self.retryNoticePrefix) Trying again (\(retries) of \(NetworkRetry.maximumRetries))…"
                }
                liveEditPreview = nil
                updateMessage(assistantID) { message in
                    message.content = ""
                    message.reasoning = nil
                }

                try await Task.sleep(for: .seconds(NetworkRetry.delay(beforeRetry: retries)))

                guard isCurrent(turn.id) else {
                    throw CancellationError()
                }
            }
        }
    }

    private static let retryNoticePrefix = "The connection dropped."

    /// Streams one reply into the transcript. Returns the tools it asked for, along with
    /// anything the model needs back with their results.
    private func streamReply(
        for turn: AgentTurn,
        into assistantID: LLMMessage.ID,
        tokenBudget: Int
    ) async throws -> (calls: [ToolCallRequest], providerReply: ProviderReply?) {
        let request = ConversationHistory.fitted(turn.requestMessages, tokenBudget: tokenBudget)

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

            countOutput(pendingText.count + pendingReasoning.count)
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
                    countOutput(toolCalls.reduce(0) { $0 + $1.argumentsJSON.count })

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
        turn: inout AgentTurn
    ) async -> [PendingToolProposal]? {
        var undecided: [PendingToolProposal] = []

        // Use at most about a quarter of the context for any one result (characters ÷ 4 ≈
        // tokens), so a big read or search can't crowd out the conversation.
        let resultLimit = min(
            ProjectAgentTools.maxToolResultCharacters,
            max(2_000, turn.model.workingContextLength)
        )

        for call in calls {
            if call.name == ImageGeneration.toolName {
                await generateImage(for: call, turn: &turn)

                guard isCurrent(turn.id) else {
                    return nil
                }

                continue
            }

            if call.name == SubAgents.toolName {
                let result = await runSubAgents(call, turn: turn, resultLimit: resultLimit)

                guard isCurrent(turn.id) else {
                    return nil
                }

                addToolResult(result, callID: call.id, to: &turn)
                continue
            }

            // The web doesn't touch the project, so it works in any chat and any mode.
            if WebAccess.toolNames.contains(call.name) {
                let result = turn.options.canBrowseWeb
                    ? await WebAccess.run(
                        call,
                        characterLimit: resultLimit,
                        searchConnection: WebAccess.searchConnection(in: APIProviderCatalog.all())
                    )
                    : "Error: web access is turned off in Settings › Agent."

                guard isCurrent(turn.id) else {
                    return nil
                }

                addToolResult(result, callID: call.id, to: &turn)
                continue
            }

            guard let projectContext = turn.projectContext else {
                addToolResult("Error: '\(call.name)' isn’t available in this chat. It has no project.", callID: call.id, to: &turn)
                continue
            }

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

    // MARK: - Helper agents

    /// Runs the helper agents a `run_agents` call asks for, all at once, and returns their
    /// reports for the agent. Stopping the turn stops them too.
    private func runSubAgents(_ call: ToolCallRequest, turn: AgentTurn, resultLimit: Int) async -> String {
        guard turn.options.canRunAgents, turn.model.provider == .api, let projectContext = turn.projectContext else {
            return "Error: helper agents aren’t available here. Do the work yourself."
        }

        let assignments = SubAgents.assignments(argumentsJSON: call.argumentsJSON)

        guard !assignments.isEmpty else {
            return "Error: \(SubAgents.toolName) needs a list of agents, each with a title and a task."
        }

        // Helpers think less, so they finish sooner, and they can't start helpers of their own.
        var options = turn.options

        if options.intelligence.effort > .medium {
            options.applyIntelligencePreset(.medium)
        }

        options.canRunAgents = false
        options.canGenerateImages = false
        options.canBrowseWeb = false

        let runner = SubAgentRunner(model: turn.model, options: options, context: projectContext, resultLimit: resultLimit)
        let ids = assignments.indices.map { "\(call.id)-\($0)" }
        let start = Date()
        subAgents = zip(ids, assignments).map { SubAgentStatus(id: $0, title: $1.title, startedAt: start) }

        // The chat keeps the reports once they're added, and the panel reads them from there.
        defer { subAgents = [] }

        let reports = await withTaskGroup(of: (Int, SubAgents.Report).self) { group in
            for (index, assignment) in assignments.enumerated() {
                let id = ids[index]

                group.addTask {
                    let report = await runner.run(assignment) { progress in
                        await self.updateSubAgent(id) { $0.progress = progress }
                    }

                    return (index, report)
                }
            }

            var reports = [SubAgents.Report?](repeating: nil, count: assignments.count)

            for await (index, report) in group {
                reports[index] = report
                updateSubAgent(ids[index]) { $0.report = report }
            }

            return reports.compactMap(\.self)
        }

        return SubAgents.resultText(reports)
    }

    private func updateSubAgent(_ id: String, _ change: (inout SubAgentStatus) -> Void) {
        if let index = subAgents.firstIndex(where: { $0.id == id }) {
            change(&subAgents[index])
        }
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
        images: [MessageAttachment]? = nil,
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
            diffPath: edit?.path,
            attachments: images
        )

        appendMessage(toolMessage)
        turn.requestMessages.append(toolMessage)
    }

    // MARK: - Pictures

    /// Draws a picture for `generate_image` and adds it to the chat.
    private func generateImage(for call: ToolCallRequest, turn: inout AgentTurn) async {
        guard let connection = turn.imageConnection else {
            addToolResult("Error: no connection can draw pictures. Add a Google Gemini, Vertex AI, or OpenAI connection in Models.", callID: call.id, to: &turn)
            return
        }

        guard var request = ImageGeneration.Request(argumentsJSON: call.argumentsJSON) else {
            addToolResult("Error: generate_image needs a prompt describing the picture.", callID: call.id, to: &turn)
            return
        }

        if request.editsLastImage {
            request.sourceImage = latestImage()
        }

        // Follows the chat's Intelligence, like the rest of the reply.
        let quality = ImageGeneration.Quality(intelligence: turn.options.intelligence)

        do {
            let images = try await ImageGeneration.generate(request, with: connection, quality: quality)

            guard isCurrent(turn.id) else {
                return
            }

            addToolResult(
                ImageGeneration.resultText(for: images, request: request),
                callID: call.id,
                images: images,
                to: &turn
            )
        } catch {
            guard isCurrent(turn.id) else {
                return
            }

            addToolResult("Error: the picture couldn’t be drawn. \(error.localizedDescription)", callID: call.id, to: &turn)
        }
    }

    /// The newest picture in the chat: one the user attached, or one that was drawn.
    private func latestImage() -> MessageAttachment? {
        for message in messages.reversed() where message.role == .user || message.role == .tool {
            if let image = message.attachments?.last(where: { $0.kind == .image }) {
                return image
            }
        }

        return nil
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

        streamTask = Task { [weak self] in
            do {
                guard let summary = try await self?.summary(of: transcript),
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

    /// A summary of `transcript` that the chat can carry on from, written by this chat's model.
    private func summary(of transcript: [LLMMessage]) async throws -> String {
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

        return try await generateText(request, model: model, options: options)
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
        subAgents = []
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
        applyResponseSettings(settings)
        includeProjectContext = settings.includeProjectContext
        includeGitChanges = settings.includeGitChanges
        projectContextTokenBudget = settings.contextTokenBudget
        autoCompact = settings.autoCompact
        allowParallelAgents = settings.allowParallelAgents
        allowTerminalCommands = settings.allowTerminalCommands
        allowWebAccess = settings.allowWebAccess
        requireTerminalConfirmation = settings.requireTerminalConfirmation
        commandAllowlist = settings.commandAllowlist
        verifyEdits = settings.verifyEditsByBuilding
        userRules = settings.userRules
        notifyWhenFinished = settings.notifyWhenFinished
        showNotifications = settings.showNotifications
        playSoundWhenDone = settings.playSoundWhenDone
        keepModelLoaded = settings.keepModelLoaded
        autoLoadSelectedModel = settings.autoLoadSelectedModel

        // Each chat keeps its own mode, Intelligence and model. Others, and blank pages, use
        // the ones chosen most recently.
        let mode = chatAgentMode ?? settings.agentMode

        if agentMode != mode {
            agentMode = mode
        }

        if let model = chatModel ?? settings.selectedModel(in: availableModels), model != selectedModel {
            selectedModel = model
        }
    }

    /// The response options from Settings, with this chat's own Intelligence level.
    func applyResponseSettings(_ settings: AppSettings) {
        var options = settings.generationOptions

        if let level = chatIntelligence, level != options.intelligence {
            options.applyIntelligencePreset(level)
        }

        if generationOptions != options {
            generationOptions = options
        }
    }

    private var chatIntelligence: LLMGenerationOptions.Intelligence? {
        activeItem?.intelligence.flatMap(LLMGenerationOptions.Intelligence.init(rawValue:))
    }

    private var chatAgentMode: AgentMode? {
        activeItem?.agentMode.flatMap(AgentMode.init(rawValue:))
    }

    /// The model this chat, or this project's blank page, was set to, if it's still available.
    private var chatModel: LLMModel? {
        activeItem?.modelID.flatMap { id in
            availableModels.first { $0.id == id }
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
