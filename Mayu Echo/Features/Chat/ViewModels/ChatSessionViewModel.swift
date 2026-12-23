import AppKit
import Foundation
import Combine
import SwiftData

/// A model-proposed action (file edit, delete, move, or shell command) awaiting the user's
/// decision.
enum PendingToolProposal: Identifiable {
    case edit(ProjectFileEditProposal)
    case move(ProjectFileMoveProposal)
    case command(ProjectCommandProposal)
    /// A tool on one of the user's MCP servers.
    case external(ExternalToolProposal)
    /// A question for the user, with choices.
    case question(QuestionProposal)

    var id: UUID {
        switch self {
        case .edit(let proposal): return proposal.id
        case .move(let proposal): return proposal.id
        case .command(let proposal): return proposal.id
        case .external(let proposal): return proposal.id
        case .question(let proposal): return proposal.id
        }
    }

    var toolCallID: String {
        switch self {
        case .edit(let proposal): return proposal.toolCallID
        case .move(let proposal): return proposal.toolCallID
        case .command(let proposal): return proposal.toolCallID
        case .external(let proposal): return proposal.toolCallID
        case .question(let proposal): return proposal.toolCallID
        }
    }

    /// A change to a file, which a checkpoint can undo: an edit, a delete, or a move.
    var isEdit: Bool {
        switch self {
        case .edit, .move: return true
        case .command, .external, .question: return false
        }
    }
}

/// The agent's question, waiting for the user's answer.
struct QuestionProposal: Identifiable {
    let id = UUID()
    let toolCallID: String
    let question: UserQuestions.Question
}

/// A call to a tool on one of the user's MCP servers, waiting for the user's go-ahead.
struct ExternalToolProposal: Identifiable {
    let id = UUID()
    let toolCallID: String
    let tool: ExternalToolSpec
    let argumentsJSON: String
}

/// What the model asked for in one step: its tools, and anything the provider needs back with
/// their results.
typealias StepReply = (calls: [ToolCallRequest], providerReply: ProviderReply?)

/// A message written while the agent was busy. It joins the work at the agent's next step,
/// or is sent when the agent finishes.
struct QueuedPrompt: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let attachments: [MessageAttachment]
    /// It joins the work at the agent's next step, or goes first when the turn ends. Set when
    /// it's sent while the agent works, unless it's a command (see `send`).
    var sendsAtNextStep = false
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
    /// Where this turn's first message is in `requestMessages`. Later user messages (a nudge,
    /// or one sent while the agent worked) are part of the same turn.
    var turnStart: Int?
    /// Messages that joined the turn and mention something with @, which is loaded before the
    /// next reply: where each is in `requestMessages`, and its text.
    var joinedMentions: [(index: Int, text: String)] = []
    var iteration = 0
    /// What each step asked for, to notice an agent that keeps making the same request.
    var stepSignatures: [String] = []
    /// How many times the agent was asked to carry on after stopping short.
    var nudges = 0
    /// Set when helper agents couldn't get through for minutes. The turn stops there instead
    /// of running into the same trouble itself.
    var stalled: String?
    /// How the chat searches the web, if it does (see `ChatFeatures`).
    var searchMethod: WebAccess.SearchMethod?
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
    @Published private(set) var isGenerating = false {
        didSet { updateKeepAwake() }
    }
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
            // A project only keeps a mode the user chose for it (see `chooseMode`). Its blank
            // page shows the mode chosen last, which isn't a choice for the project.
            if let activeItem, !activeItem.isProject, activeItem.agentMode != agentMode.rawValue {
                activeItem.agentMode = agentMode.rawValue
            }
        }
    }
    /// The part of an edit the user kept, when they didn't keep all of it.
    private struct PartialEdit {
        let content: String
        let note: String
    }

    /// Edits accepted in part, by proposal, until they're made.
    private var partialEdits: [UUID: PartialEdit] = [:]
    /// The user's answers to the agent's questions, by question, until they're sent.
    private var answers: [UUID: String] = [:]
    /// Commands the agent left running, like a dev server, by their IDs ("bg1").
    private var runningInBackground: [String: BackgroundCommand] = [:]
    private var backgroundCount = 0
    private var isBackgroundRefreshScheduled = false
    /// The commands left running in the background, and ones that have ended, oldest first.
    @Published private(set) var backgroundCommands: [BackgroundCommand.Snapshot] = []
    /// File changes and shell commands proposed by the model that are awaiting approval.
    @Published private(set) var pendingProposals: [PendingToolProposal] = [] {
        didSet {
            updateKeepAwake()
            approvalChoices.keepOnly(Set(pendingProposals.map(\.id)))

            // What's waiting now matters more than what was decided before it.
            if !pendingProposals.isEmpty {
                clearApprovalOutcome()
            }
        }
    }
    /// What was just decided, shown for a moment where the last card was. Not while others are
    /// still waiting: it would only push them around.
    @Published private(set) var approvalOutcome: ApprovalOutcome?
    static let approvalOutcomeTime: Duration = .seconds(1.2)
    /// What's been decided so far on their cards.
    let approvalChoices = ApprovalChoices()
    /// What changes as fast as the model writes: the reply, an edit's content, a command's
    /// output. Views that show these read them from here, so each token doesn't redraw the
    /// whole chat screen.
    let live = LiveTurn()
    /// The edit being written, shown before its proposal card appears.
    private(set) var liveEditPreview: LiveEditPreview? {
        get { live.editPreview }
        set {
            if newValue?.id != live.editPreview?.id {
                live.editPreview = newValue
            }
        }
    }
    /// Whether the reply streaming into `live` has words yet. The chat's copy of it catches up
    /// once it has, because the conversation shows a reply with words differently.
    private var liveReplyHasAnswer = false
    @Published private(set) var liveCommand: LiveCommand?
    /// The agent's current task list.
    @Published private(set) var todos: [AgentTodo] = []
    /// The sentence that says what the task list's plan is, if the agent wrote one.
    @Published private(set) var todoSummary: String?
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
    /// When `turnProgress` last changed its count. It changes at most once a second, as the
    /// label showing it does: each change redraws the chat screen.
    private var turnProgressUpdatedAt = Date.distantPast
    /// Why the last turn failed. Kept out of the transcript so the model never reads an error
    /// as something it said.
    @Published private(set) var turnError: String? {
        didSet {
            if turnError == nil {
                failedToSummarize = false
            }
        }
    }
    /// Whether `turnError` is from summarizing, so Try Again summarizes again. Asking for a
    /// reply instead would replace the last one.
    private var failedToSummarize = false
    /// A short status message, such as the result of restoring a checkpoint.
    @Published var notice: String?
    /// Set by `/clear`, so the view can ask before deleting anything.
    @Published var isConfirmingClear = false {
        didSet {
            // Once the user has answered, the messages queued behind a `/clear` go on. Just
            // after, so a confirmed clear has happened by then.
            if oldValue, !isConfirmingClear, queueWaitsForClear {
                Task { @MainActor [weak self] in
                    self?.queueWaitsForClear = false
                    self?.sendQueuedPrompts()
                }
            }
        }
    }
    /// Whether queued messages are waiting for the answer to a queued `/clear`.
    private var queueWaitsForClear = false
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
    /// The model's reply to one step, while it's being written, so Send now can cut it short.
    @Published private var replyInProgress: Task<StepReply, Error>?
    /// Send now cut the reply short.
    private var isReplyInterrupted = false
    /// The reply being written has started asking for a step, like an edit, so it's past
    /// thinking.
    private var isReplyAskingForStep = false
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
        Self.liveSessions.add(self)
    }

    /// Every session that's open, in every window, so quitting can say what it would stop.
    private static let liveSessions = NSHashTable<ChatSessionViewModel>.weakObjects()

    /// What quitting now would stop, in every window.
    static var runningWork: RunningWork {
        RunningWork(in: liveSessions.allObjects)
    }

    /// Stops every agent and command as the app quits. Stopping saves what a reply has written
    /// so far, which otherwise lived only in memory, and ends the command an agent is running
    /// along with everything that command started.
    static func stopAllForQuit() {
        for session in liveSessions.allObjects {
            if session.isGenerating {
                session.cancel()
            }

            session.stopAllBackgroundCommands()
        }
    }

    /// The chat this session is working on.
    var activeChatID: PersistentIdentifier? {
        activeItemID
    }

    /// Whether this session's chat has been deleted, such as from another window.
    var isChatDeleted: Bool {
        activeItem.map { $0.isDeleted || $0.modelContext == nil } ?? false
    }

    /// Stops, and lets go of a chat that's already been deleted, without writing to it.
    func detachFromDeletedChat() {
        // The chat's saved messages went with it.
        persistedMessages = [:]
        activeItem = nil
        cancel()
        stopAllBackgroundCommands()
        activeItemID = nil
        messages = []
        queuedPrompts = []
        turnError = nil
        notice = nil
    }

    /// The settings that say what an agent may do. They reach every chat at once, including
    /// ones working in the background, so turning something off stops it there too.
    func applyPermissions(from settings: AppSettings) {
        allowTerminalCommands = settings.allowTerminalCommands
        allowWebAccess = settings.allowWebAccess
        requireTerminalConfirmation = settings.requireTerminalConfirmation
        commandAllowlist = settings.commandAllowlist
        allowParallelAgents = settings.allowParallelAgents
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
        // They belong to the chat that started them.
        stopAllBackgroundCommands()
        runningInBackground = [:]
        backgroundCommands = []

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
        warmUpSemanticIndex()
    }

    /// Indexes the project for `semantic_search` in the background, so the agent's first
    /// search doesn't wait.
    private func warmUpSemanticIndex() {
        guard let projectPath = activeProjectPath else {
            return
        }

        let context = ProjectAgentContext(rootPath: projectPath, bookmarkData: activeProjectBookmarkData)

        Task.detached(priority: .utility) {
            ProjectAgentTools.warmUpSemanticIndex(context: context)
        }
    }

    // MARK: - Sending

    /// Sends a message. While the agent is busy, it joins the work at the agent's next step,
    /// and the agent decides whether it's about the work at hand or a
    /// request for after it. A reply that's only been thinking so far starts again with it
    /// instead, since it's most likely a correction, and nothing on screen is lost. Commands
    /// like /clear or `$ ls` wait until the agent finishes.
    func send(_ text: String, attachments: [MessageAttachment] = []) {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !prompt.isEmpty || !attachments.isEmpty else {
            return
        }

        if isGenerating {
            var queued = QueuedPrompt(text: prompt, attachments: attachments)
            queued.sendsAtNextStep = canJoinTurn(queued)
            queuedPrompts.append(queued)

            if queued.sendsAtNextStep, isReplyStillThinking {
                interruptReplyInProgress()
            }
        } else {
            dispatch(prompt, attachments: attachments)
        }
    }

    /// Whether sending this adds to the conversation. Some commands only change a setting
    /// (`/plan` by itself), or have nothing to act on before a chat has started (`/clear`,
    /// `/compact`), so a blank page doesn't need a chat made for them.
    func startsConversation(_ text: String, attachments: [MessageAttachment]) -> Bool {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !prompt.hasPrefix("$ "),
              let invocation = SlashCommandCatalog.invocation(for: prompt, commands: slashCommands) else {
            return true
        }

        switch invocation.command.behavior {
        case .mode:
            return !(invocation.arguments.isEmpty && attachments.isEmpty)
        case .clear, .compact:
            return !messages.isEmpty
        case .terminal, .prompt:
            return true
        }
    }

    /// Why a command the user typed can't run, or nil if it can, and for ordinary messages.
    /// Asked before anything changes, so what they typed isn't lost.
    func refusal(of text: String) -> String? {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let command: String

        if prompt.hasPrefix("$ ") {
            command = String(prompt.dropFirst(2))
        } else if let invocation = SlashCommandCatalog.invocation(for: prompt, commands: slashCommands),
                  case .terminal = invocation.command.behavior {
            command = invocation.arguments
        } else {
            return nil
        }

        guard allowTerminalCommands else {
            return "Terminal commands are turned off in Settings → Agent."
        }

        return command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Add a command to run, like /terminal git status."
            : nil
    }

    func removeQueuedPrompt(_ prompt: QueuedPrompt) {
        queuedPrompts.removeAll { $0.id == prompt.id }
    }

    /// Sends a queued message now. While the model is thinking or writing, that reply is cut
    /// short and the step starts again with the message, so the agent reads it right away.
    /// Nothing that's done is lost: what the reply had written stays, and a step that's
    /// running, like a command or helper agents, isn't cut. Its message joins the next step.
    /// A command that can't join a turn goes first when the turn ends.
    func sendQueuedPromptNow(_ prompt: QueuedPrompt) {
        guard let index = queuedPrompts.firstIndex(where: { $0.id == prompt.id }) else {
            return
        }

        guard isGenerating else {
            removeQueuedPrompt(prompt)
            dispatch(prompt.text, attachments: prompt.attachments)
            return
        }

        var marked = queuedPrompts.remove(at: index)
        marked.sendsAtNextStep = true

        // After any already waiting for the next step, ahead of the rest.
        let position = queuedPrompts.firstIndex { !$0.sendsAtNextStep } ?? queuedPrompts.count
        queuedPrompts.insert(marked, at: position)

        if canJoinTurn(marked) {
            interruptReplyInProgress()
        }
    }

    /// Whether Send now would cut the model's reply short, rather than wait for the step
    /// that's running.
    var canInterruptReply: Bool {
        replyInProgress != nil
    }

    /// Whether the reply being written is still only thinking: no words on screen, and no
    /// step it has started asking for. A message sent now starts it again.
    var isReplyStillThinking: Bool {
        guard replyInProgress != nil, !isReplyAskingForStep else {
            return false
        }

        guard let id = currentAssistantMessageID,
              let reply = messages.first(where: { $0.id == id }) else {
            return true
        }

        return !WorkingRow.hasAnswer(live.current(reply))
    }

    /// Cuts the reply being written short, so the step starts again with the messages sent for
    /// it. While tools run there's no reply to cut, and the messages join the next step.
    private func interruptReplyInProgress() {
        guard let replyInProgress else {
            return
        }

        isReplyInterrupted = true
        replyInProgress.cancel()
    }

    /// With nothing running, no message waits for a next step: after Stop, an error, or a
    /// chat switch, they wait in the queue as usual, and don't join some later turn.
    private func clearNextStepMarks() {
        guard queuedPrompts.contains(where: \.sendsAtNextStep) else {
            return
        }

        for index in queuedPrompts.indices {
            queuedPrompts[index].sendsAtNextStep = false
        }
    }

    /// Whether a message can join a turn that's under way: plain messages can, but commands
    /// like /clear or `$ ls` start something of their own.
    private func canJoinTurn(_ prompt: QueuedPrompt) -> Bool {
        !prompt.text.hasPrefix("$ ") && SlashCommandCatalog.invocation(for: prompt.text, commands: slashCommands) == nil
    }

    /// Adds the messages sent for the agent's next step to the chat and to the request, so
    /// the agent reads them before its next reply.
    private func deliverMessagesForNextStep(_ turn: inout AgentTurn, afterInterruption: Bool = false) {
        let ready = queuedPrompts.filter { $0.sendsAtNextStep && canJoinTurn($0) }

        guard !ready.isEmpty else {
            return
        }

        let readyIDs = Set(ready.map(\.id))
        queuedPrompts.removeAll { readyIDs.contains($0.id) }

        for prompt in ready {
            let message = LLMMessage(
                role: .user,
                content: prompt.text,
                attachments: prompt.attachments.isEmpty ? nil : prompt.attachments
            )
            appendMessage(message)

            // The chat shows the message as written. The request says when it arrived, so the
            // agent can tell whether it changes the work or comes after it.
            var request = message
            request.content = Self.messageSentDuringWork(prompt.text, cutReplyShort: afterInterruption)
            turn.requestMessages += ConversationHistory.prepared(from: [request], supportsImages: turn.model.provider == .api)

            if !FileMentionParser.mentions(in: prompt.text).isEmpty,
               let index = turn.requestMessages.lastIndex(where: { $0.role == .user }) {
                turn.joinedMentions.append((index, prompt.text))
            }
        }

        // The user has given a new direction, so the agent starts afresh on repeats and nudges.
        turn.stepSignatures = []
        turn.nudges = 0
    }

    /// Loads what the messages that joined this turn mention with @ (files, the diff, web
    /// pages), as a turn's first message has done for it.
    private func loadJoinedMentions(in turn: inout AgentTurn) async {
        let pending = turn.joinedMentions

        guard !pending.isEmpty else {
            return
        }

        turn.joinedMentions = []
        let projectPath = turn.projectContext?.rootPath
        let bookmarkData = turn.projectContext?.bookmarkData
        let budget = min(100_000, turn.model.workingContextLength)

        for (index, text) in pending {
            // Off the main actor: this reads files, runs git, and may load web pages.
            let context = await Task.detached(priority: .userInitiated) {
                await MentionResolver.attachedContext(
                    for: text,
                    projectPath: projectPath,
                    bookmarkData: bookmarkData,
                    characterBudget: budget
                )
            }.value

            if let context, turn.requestMessages.indices.contains(index) {
                turn.requestMessages[index].content = context + "\n\n" + turn.requestMessages[index].content
            }
        }
    }

    /// A message that joined the agent's work, as the agent reads it.
    ///
    /// - Parameter cutReplyShort: The user sent it now, which cut the agent's reply short.
    static func messageSentDuringWork(_ text: String, cutReplyShort: Bool = false) -> String {
        """
        The user sent this while you were working\(cutReplyShort ? ", which cut your last reply short" : ""):

        \(text.isEmpty ? "(attachments only)" : text)

        If it's about what you're doing, take it into account and carry on. If it's a separate \
        request, finish what you're doing first, then handle it before you end your turn.
        """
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
            self.addMessagesSentWhileSummarizing()
            self.streamAssistantResponse()
        }
    }

    /// Messages sent while the earlier ones were being summarized. The reply hasn't started, so
    /// it answers them along with the one it's for.
    private func addMessagesSentWhileSummarizing() {
        let ready = queuedPrompts.filter { $0.sendsAtNextStep && canJoinTurn($0) }
        let readyIDs = Set(ready.map(\.id))
        queuedPrompts.removeAll { readyIDs.contains($0.id) }

        for prompt in ready {
            appendMessage(LLMMessage(
                role: .user,
                content: prompt.text,
                attachments: prompt.attachments.isEmpty ? nil : prompt.attachments
            ))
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

        // The last message is a finished reply, not one that was cut off.
        if failedToSummarize {
            turnError = nil
            compactConversation()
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

    /// Whether trying again carries on with work already done in this turn, rather than
    /// starting the reply afresh: the steps that finished are kept, so the button says Continue.
    var retryContinues: Bool {
        let turn = messages.lastIndex { $0.role == .user }.map { messages[$0...] } ?? messages[...]
        return turn.contains { $0.role == .tool }
    }

    // MARK: - Commands the user types

    private func startTerminalCommand(_ rawCommand: String, userPrompt: String) {
        let command = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)

        // Also for one that waited in the queue while the setting changed.
        if let refusal = refusal(of: userPrompt) {
            notice = refusal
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

            // Clipped like the model's own commands: this is sent with every later request,
            // and a long build log would otherwise overflow the model's context.
            let limit = min(
                ProjectAgentTools.maxToolResultCharacters,
                max(2_000, self.selectedModel.workingContextLength)
            )

            guard self.isCurrent(turnID) else {
                self.keepOutput(of: result, limit: limit) { $0.id == toolMessage.id }
                return
            }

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
        let running = LiveCommand(command: command)
        let tail = OutputTail()
        live.commandOutput = ""
        liveCommand = running

        // Update the view at a steady pace, however quickly the command prints.
        let refresher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                let output = tail.text

                guard !Task.isCancelled, let self, self.liveCommand?.id == running.id else {
                    return
                }

                // Only the views showing the output follow it.
                if self.live.commandOutput != output {
                    self.live.commandOutput = output
                }
            }
        }

        defer {
            refresher.cancel()

            if liveCommand?.id == running.id {
                liveCommand = nil
                live.commandOutput = ""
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

    /// A command that was stopped keeps what it printed. Until now the chat only says it was
    /// cancelled and may not have run, which isn't so, and the agent would believe it.
    private func keepOutput(
        of result: TerminalCommandResult,
        limit: Int,
        in isResult: (LLMMessage) -> Bool
    ) {
        // Gone if the chat was cleared or another one is shown.
        guard let stopped = messages.first(where: { isResult($0) && $0.content == ToolOutcome.cancelledMessage }) else {
            return
        }

        updateMessage(stopped.id) { $0.content = self.terminalResultContent(result, outputLimit: limit) }
        saveContext()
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

    /// The chat as Markdown, for Copy as Markdown and Export. It reads like the chat on
    /// screen: the model's thinking and the tools' raw results are left out, and the steps
    /// the agent took are listed in a line each under the reply that took them.
    func exportConversationMarkdown() -> String {
        var markdown = "# \(activeItem?.title ?? "Conversation")\n\n"
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short

        for message in messages {
            var section = ""

            switch message.role {
            case .user:
                section = "## You · \(formatter.string(from: message.createdAt))\n\n"
                section += (message.attachments ?? [])
                    .filter { $0.kind != .command }
                    .map { "_Attached: \($0.name)_\n\n" }
                    .joined()
                section += message.content
            case .assistant:
                let answer = ReasoningText.split(message.content).answer
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let steps = (message.toolCalls ?? []).map { "- \(ToolCallSummary(call: $0).requestTitle)" }

                guard !answer.isEmpty || !steps.isEmpty else {
                    continue
                }

                section = "## Assistant\n\n"
                section += [answer, steps.joined(separator: "\n")]
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n\n")
            case .tool:
                // Summed up by the step that asked for it.
                continue
            case .system:
                guard ConversationHistory.isSummary(message) else {
                    continue
                }

                section = "## Summary of earlier messages\n\n\(message.content)"
            }

            markdown += "\(section)\n\n---\n\n"
        }

        return markdown
    }

    func clearMessages() {
        if isGenerating {
            cancel()
        }

        stopAllBackgroundCommands()
        runningInBackground = [:]
        backgroundCommands = []
        // How full the context was, and what helpers had read, were the old conversation's.
        requestOverhead = nil
        HelperCheckpoints.clear(chat: activeItemID)

        removeMessages(from: 0)

        // Messages queued behind a `/clear` are for the cleared chat, so they stay.
        if !queueWaitsForClear {
            queuedPrompts = []
        }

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

        // Before anything is stopped or removed.
        if let refusal = refusal(of: editedContent) {
            notice = refusal
            return false
        }

        if isGenerating {
            cancel()
        }

        guard let index = messages.firstIndex(where: { $0.id == id && $0.role == .user }) else {
            return false
        }

        // A command is run again, as if it had just been typed. Sent on as a message, the
        // model was asked to reply to the text "$ git status" and nothing ran.
        if Self.runsWithoutTheModel(editedContent, commands: slashCommands) {
            let kept = (messages[index].attachments ?? []).filter { $0.kind != .command }
            removeMessages(from: index)
            activeItem?.timestamp = Date()
            dispatch(editedContent, attachments: kept)
            return true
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

    /// Whether a message is something the app does itself: `$ command`, or a slash command
    /// that runs a command, compacts, clears, or changes the mode.
    static func runsWithoutTheModel(_ text: String, commands: [SlashCommand]) -> Bool {
        if text.hasPrefix("$ ") {
            return true
        }

        guard let invocation = SlashCommandCatalog.invocation(for: text, commands: commands) else {
            return false
        }

        switch invocation.command.behavior {
        case .terminal, .compact, .clear, .mode: return true
        case .prompt: return false
        }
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
        turnProgressUpdatedAt = .distantPast
        turnProgress = TurnProgress(startedAt: Date())
        return turnID
    }

    /// Whether the Mac is being kept awake for the agent.
    var isKeepingMacAwake: Bool {
        workActivity != nil
    }

    /// Keeps the Mac awake while the agent works, but not while it waits for the user to
    /// approve something, which could be a long time.
    private func updateKeepAwake() {
        let shouldKeepAwake = isGenerating && pendingProposals.isEmpty

        if shouldKeepAwake, workActivity == nil {
            workActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: "The agent is working"
            )
        } else if !shouldKeepAwake, let activity = workActivity {
            ProcessInfo.processInfo.endActivity(activity)
            workActivity = nil
        }
    }

    /// Adds streamed text to the turn's running total, at the pace the screen updates.
    private func countOutput(_ characters: Int) {
        guard characters > 0, turnProgress != nil else {
            return
        }

        turnOutputCharacters += characters

        let now = Date()

        guard now.timeIntervalSince(turnProgressUpdatedAt) >= 1 else {
            return
        }

        turnProgressUpdatedAt = now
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

        let didDispatch = sendQueuedPrompts()

        guard !isGenerating else {
            return
        }

        clearNextStepMarks()

        // If the other session is using the model, unloading it would cut off its reply.
        if case LLMEngineError.localModelInUse? = error as? LLMEngineError {
            // Leave it loaded.
            usedLocalModel = nil
        } else {
            unloadModelIfNeeded()
        }

        if !didDispatch || turnError != nil {
            requestAttention(turnError == nil ? .finished : .failed)
        }
    }

    /// Sends queued messages until one starts a turn or the queue is empty. Some (like /plan
    /// with no text) don't start one. `/clear` asks first, so the messages behind it wait for
    /// the answer instead of starting in a chat that's about to be cleared.
    ///
    /// - Returns: Whether anything was sent.
    @discardableResult
    private func sendQueuedPrompts() -> Bool {
        var didDispatch = false

        while turnError == nil, !isGenerating, !isConfirmingClear, !queuedPrompts.isEmpty {
            let next = queuedPrompts.removeFirst()
            dispatch(next.text, attachments: next.attachments)
            didDispatch = true
        }

        queueWaitsForClear = isConfirmingClear && !queuedPrompts.isEmpty
        return didDispatch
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

    /// The model on this Mac that wrote last, until it's unloaded. It isn't always the one
    /// that's selected: that can change while a reply is being written.
    private var usedLocalModel: LLMModel?
    private var unloadTask: Task<Void, Never>?
    /// How long a model stays loaded after writing something that isn't a reply, like a code
    /// suggestion. The next one often comes soon, and would only have to load it again.
    private static let sideRequestUnloadDelay: Duration = .seconds(30)

    /// Frees the model on this Mac, if Settings says to after each reply.
    private func unloadModelIfNeeded(after delay: Duration = .zero) {
        guard !keepModelLoaded, let model = usedLocalModel else {
            return
        }

        unloadTask?.cancel()
        unloadTask = Task { [weak self, engine] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }

            // Another turn may have started, and would only have to load it again. When this
            // chat has been closed since, nothing else would free the model.
            guard !Task.isCancelled, self?.isGenerating != true else {
                return
            }

            self?.usedLocalModel = nil
            await engine.unloadWhenIdle(model: model)
        }
    }

    /// Notes that a model is about to write, so it's freed afterwards.
    private func willUse(_ model: LLMModel) {
        guard model.provider != .api else {
            return
        }

        unloadTask?.cancel()
        usedLocalModel = model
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
        // The chat only uses its own model's connection, never another one's key: see
        // `ChatFeatures`. Offline, it neither draws nor searches.
        let isOnline = NetworkWatcher.shared.isOnline
        let features = ChatFeatures.choose(
            for: model,
            connections: connections,
            isOnline: isOnline,
            allowWebAccess: allowWebAccess
        )
        let imageConnection = features.imageConnection
        var options = generationOptions
        options.canGenerateImages = imageConnection != nil
        options.canBrowseWeb = features.search != nil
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
            imageConnection: imageConnection,
            searchMethod: features.search
        )
        let instructions = PromptInstructions(
            modelName: PromptInstructions.name(of: model),
            mode: agentMode,
            toolAccess: turn.toolAccess,
            verifyEdits: verifyEdits && allowTerminalCommands,
            userRules: userRules,
            canGenerateImages: imageConnection != nil,
            canBrowseWeb: options.canBrowseWeb,
            canRunAgents: options.canRunAgents,
            isOffline: !isOnline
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

                // The chat model chooses the image model for each picture, from the ones the
                // chat's connection offers now, so nothing about them is fixed in the app.
                var instructions = instructions

                if let imageConnection {
                    instructions.imageModels = await ImageGeneration.offeredModels(for: imageConnection)
                    instructions.imagePreference = ImageGeneration.Preference(intelligence: turn.options.intelligence)
                }

                // The user's MCP servers. Ask and Plan only get the tools that only read.
                var readyTurn = turn
                let serverTools = await MCPRegistry.shared.tools().filter { tool in
                    instructions.mode.toolAccess == .full || tool.isReadOnly
                }
                instructions.connectedServers = Array(Set(serverTools.map(\.serverName))).sorted()
                // The agent can ask the user to decide something, in a chat with a project, and
                // make a document file in any chat, but only when the user asked for a file.
                // Or when the chat already made one: "make it shorter" means the file again.
                let asksForFile = (chatMessages.last { $0.role == .user }
                    .map { DocumentTools.isRequested(by: $0.content) } ?? false)
                    || chatMessages.contains { $0.toolCalls?.contains { $0.name == DocumentTools.toolName } == true }
                readyTurn.options.externalTools = (turn.toolAccess.allowsTools ? [UserQuestions.spec] : [])
                    + (asksForFile ? [DocumentTools.spec] : [])
                    + serverTools

                guard self.isCurrent(turnID) else {
                    return
                }

                // Off the main actor: this reads files, runs git, and may load web pages.
                let requestInstructions = instructions
                let requestOptions = readyTurn.options

                let requestMessages = await Task.detached(priority: .userInitiated) {
                    await Self.makeRequestMessages(
                        chatMessages: chatMessages,
                        model: model,
                        options: requestOptions,
                        instructions: requestInstructions,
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

                readyTurn.requestMessages = requestMessages
                readyTurn.turnStart = requestMessages.lastIndex { $0.role == .user }
                self.requestOverhead = RequestOverhead.of(
                    requestMessages: requestMessages,
                    toolAccess: turn.toolAccess,
                    images: turn.options.canGenerateImages,
                    web: turn.options.canBrowseWeb,
                    agents: turn.options.canRunAgents,
                    external: readyTurn.options.externalTools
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
        // Every message since the last reply: ones sent before it started are answered together.
        let unanswered = chatMessages.reversed().prefix { $0.role == .user }.reversed()
        let asked = unanswered.isEmpty ? chatMessages.last { $0.role == .user }.map { [$0] } ?? [] : Array(unanswered)

        // Custom commands can contain @ mentions too.
        let mentionText = asked.map { message in
            let commands = (message.attachments ?? [])
                .filter { $0.kind == .command }
                .compactMap(\.textContent)

            // A command's instructions already include the text typed after it.
            return commands.isEmpty ? message.content : commands.joined(separator: "\n")
        }.joined(separator: "\n")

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

            await loadJoinedMentions(in: &turn)

            guard isCurrent(turn.id) else {
                return
            }

            guard let (calls, providerReply) = try await streamStep(for: turn, into: assistantID) else {
                // Send now cut the reply short. The step starts again with the new message.
                guard isCurrent(turn.id) else {
                    return
                }

                keepInterruptedReply(assistantID, in: &turn)

                guard prepareNextIteration(&turn, afterInterruption: true) else {
                    return
                }

                continue
            }

            guard isCurrent(turn.id) else {
                return
            }

            // Without a project, the only tool is drawing pictures.
            guard !calls.isEmpty,
                  turn.projectContext != nil || turn.imageConnection != nil || turn.options.canBrowseWeb
                    || !turn.options.externalTools.isEmpty else {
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

                finishReply(assistantID, afterSteps: turn.iteration > 0)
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

            // The helpers kept what they read, and the chat has their reports so far.
            // Continue carries on from here.
            if let reason = turn.stalled {
                endTurn(turn.id, error: LLMEngineError.stalled(reason))
                return
            }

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

    /// Adds the next reply, or ends the turn if the agent has reached its step limit. Messages
    /// the user sent for this step go in first.
    ///
    /// - Parameter afterInterruption: Send now cut the last reply short to make way for them.
    private func prepareNextIteration(_ turn: inout AgentTurn, afterInterruption: Bool = false) -> Bool {
        turn.iteration += 1

        guard turn.iteration < maxToolLoopIterations else {
            notice = "The agent paused after \(maxToolLoopIterations) steps. Send “continue” to keep going."
            endTurn(turn.id)
            return false
        }

        deliverMessagesForNextStep(&turn, afterInterruption: afterInterruption)
        appendAssistantPlaceholder()
        saveContext()
        return true
    }

    /// Streams one step's reply in a task of its own, so Send now can cut it short without
    /// stopping the turn. Returns nil if it did.
    private func streamStep(for turn: AgentTurn, into assistantID: LLMMessage.ID) async throws -> StepReply? {
        isReplyInterrupted = false
        isReplyAskingForStep = false

        let request = Task { [turn] in
            try await self.streamReplyRetrying(for: turn, into: assistantID)
        }

        replyInProgress = request
        defer { replyInProgress = nil }

        let result: Result<StepReply, Error>

        do {
            // Stop stops this reply too.
            result = .success(try await withTaskCancellationHandler {
                try await request.value
            } onCancel: {
                request.cancel()
            })
        } catch {
            result = .failure(error)
        }

        if isReplyInterrupted {
            isReplyInterrupted = false

            if !Task.isCancelled {
                // The reply may have finished asking for tools just before Send now. Those
                // calls are kept: the queued message goes with the next step.
                if case .success(let reply) = result, !reply.calls.isEmpty {
                    return reply
                }

                return nil
            }
        }

        return try result.get()
    }

    /// What's left of a reply Send now cut short. Words it had written stay in the chat, and
    /// the model is sent them so it knows where it was. Thinking alone isn't kept, and
    /// neither is a step it hadn't finished asking for.
    private func keepInterruptedReply(_ assistantID: LLMMessage.ID, in turn: inout AgentTurn) {
        liveEditPreview = nil
        currentAssistantMessageID = nil

        guard let index = messages.firstIndex(where: { $0.id == assistantID }) else {
            return
        }

        let answer = ReasoningText.split(messages[index].content).answer
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if answer.isEmpty {
            removeMessages(from: index)
        } else {
            var reply = assistantMessageForRequest(assistantID)
            reply.content = answer
            reply.reasoning = nil
            reply.toolCalls = nil
            reply.providerReply = nil
            turn.requestMessages.append(reply)
        }

        saveContext()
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
        var overflowRetries = 0
        /// How long nothing has got through in this step (see `NetworkRetry.patience`).
        var stalled: TimeInterval = 0

        while true {
            let attemptStart = Date()
            lastStreamEventAt = nil

            do {
                let reply = try await streamReply(for: attempt, into: assistantID, tokenBudget: tokenBudget)

                // Also one left by an earlier attempt that Send now cut short.
                if Self.isRetryNotice(notice) {
                    notice = nil
                }

                return reply
            } catch LLMEngineError.contextOverflow where overflowRetries < 2 && isCurrent(turn.id) {
                // The request was estimated to fit, but the server counted more. Send less of
                // the earlier conversation instead of ending the turn; the chat keeps all of it.
                overflowRetries += 1
                tokenBudget = tokenBudget * 7 / 10
                reducedTokenBudget = (turn.id, tokenBudget)
                liveEditPreview = nil
                updateMessage(assistantID) { message in
                    message.content = ""
                    message.reasoning = nil
                }
                notice = "\(Self.overflowNoticePrefix) Trying again with less of the earlier conversation…"
            } catch where NetworkRetry.isTransient(error) && isCurrent(turn.id) {
                // A failure that might pass doesn't end the turn: this step is tried again for
                // a few minutes, and the steps before it are kept either way.
                retries += 1

                // How long nothing has got through. A reply that was arriving before it
                // dropped was progress, so its time doesn't count.
                if lastStreamEventAt == nil {
                    stalled += Date().timeIntervalSince(attemptStart)
                }

                // Still nothing after minutes of trying: stop here. Continue carries on from
                // this step, with everything before it kept.
                if let failure = NetworkRetry.failure(for: error, stalledFor: stalled, isOnline: NetworkWatcher.shared.isOnline, attempts: retries) {
                    if Self.isRetryNotice(notice) {
                        notice = nil
                    }

                    throw failure
                }

                liveEditPreview = nil
                updateMessage(assistantID) { message in
                    message.content = ""
                    message.reasoning = nil
                }

                // Only when the Mac really is offline. A server that isn't running also fails
                // to connect, and calling that "No internet" hid the real cause.
                let offline = !NetworkWatcher.shared.isOnline
                // The server's doing, not the size of the request.
                let isBusy = switch error {
                case LLMEngineError.serverBusy, LLMEngineError.replyCutOff: true
                default: false
                }

                NetworkLog.dropped(
                    error,
                    in: "reply from \(attempt.model.repository)\(offline ? ", offline" : "")",
                    attempt: retries,
                    after: Date().timeIntervalSince(attemptStart),
                    silence: lastStreamEventAt.map { Date().timeIntervalSince($0) }
                )

                // Without internet, it waits for it to come back, for what's left of the time.
                if offline {
                    notice = "No internet connection. Waiting for it to come back…"
                    let waitStart = Date()
                    let isBack = try await NetworkWatcher.shared.waitUntilOnline(timeout: NetworkRetry.patience - stalled)
                    stalled += Date().timeIntervalSince(waitStart)

                    guard isCurrent(turn.id) else {
                        throw CancellationError()
                    }

                    guard isBack else {
                        notice = nil
                        throw NetworkRetry.failure(for: error, stalledFor: NetworkRetry.patience, isOnline: false) ?? error
                    }

                    notice = "Back online. Trying again…"
                    retries = 0
                    continue
                }

                let change: String

                if isBusy || NetworkRetry.isUnreachableServer(error) {
                    // The request never got as far as being too big or too slow.
                    change = ""
                } else {
                    // A big request can keep the model quiet until the server gives up, so the
                    // next try sends less of the earlier conversation. The chat keeps all of it.
                    let sent = ConversationHistory.estimatedTokens(
                        in: ConversationHistory.fitted(
                            turn.requestMessages,
                            tokenBudget: tokenBudget,
                            currentTurnStart: turn.turnStart
                        )
                    )

                    // A reply that thought for minutes before it dropped would likely drop
                    // again, so the next try thinks less.
                    let lowered = attempt.model.provider == .api
                        ? NetworkRetry.reducedIntelligence(attempt.options.intelligence, afterAttemptOf: Date().timeIntervalSince(attemptStart))
                        : nil

                    if let smaller = NetworkRetry.reducedBudget(afterSending: sent) {
                        tokenBudget = smaller
                        reducedTokenBudget = (turn.id, smaller)
                        change = " with less of the earlier conversation"
                    } else if let lowered {
                        attempt.options.applyIntelligencePreset(lowered)
                        change = " with \(lowered.rawValue) Intelligence, so it doesn’t think as long"
                    } else {
                        change = ""
                    }
                }

                // Says what went wrong and counts down, so it's clear it's still trying.
                let reason = NetworkRetry.reason(for: error, isOnline: true)
                let delay = NetworkRetry.delay(beforeRetry: retries)

                for remaining in stride(from: Int(delay), to: 0, by: -1) {
                    guard isCurrent(turn.id) else {
                        throw CancellationError()
                    }

                    notice = "\(reason) Trying again\(change) in \(remaining)s (attempt \(retries + 1))…"
                    try await Task.sleep(for: .seconds(1))
                }

                stalled += delay

                guard isCurrent(turn.id) else {
                    throw CancellationError()
                }

                notice = "\(reason) Trying again\(change) (attempt \(retries + 1))…"
            }
        }
    }

    private static let retryNoticePrefix = "The connection dropped."
    private static let overflowNoticePrefix = "That was too long for the model."

    /// Whether the notice is only about trying again, which goes once the reply arrives.
    private static func isRetryNotice(_ notice: String?) -> Bool {
        guard let notice else {
            return false
        }

        // Each says why first, then that it's trying again.
        return notice.contains("Trying again") || notice.hasPrefix("No internet connection")
            || notice.hasPrefix("Back online")
    }
    /// When the reply being streamed last sent something, to tell how long it was quiet
    /// before a connection dropped.
    private var lastStreamEventAt: Date?
    /// Keeps the Mac from sleeping while the agent works. Sleep drops every connection, and
    /// a long task can easily outlast the idle time.
    private var workActivity: NSObjectProtocol?

    /// Streams one reply into the transcript. Returns the tools it asked for, along with
    /// anything the model needs back with their results.
    private func streamReply(
        for turn: AgentTurn,
        into assistantID: LLMMessage.ID,
        tokenBudget: Int
    ) async throws -> (calls: [ToolCallRequest], providerReply: ProviderReply?) {
        let request = ConversationHistory.fitted(
            turn.requestMessages,
            tokenBudget: tokenBudget,
            currentTurnStart: turn.turnStart
        )

        // The text streams into `live`, and into the chat once the reply has words and when it
        // ends, however it ends.
        beginLiveReply(assistantID)
        defer { endLiveReply(assistantID) }

        let startDate = Date()
        var firstOutputDate: Date?
        var lastUpdate = Date.distantPast
        var pendingText = ""
        var pendingReasoning = ""
        var outputLength = 0
        var usage: TokenUsage?
        var calls: [ToolCallRequest] = []
        var providerReply: ProviderReply?
        var thinkingReachedLimit = false

        func flush() {
            guard !pendingText.isEmpty || !pendingReasoning.isEmpty else {
                return
            }

            appendToLiveReply(assistantID, text: pendingText, reasoning: pendingReasoning)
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

        willUse(turn.model)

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

                lastStreamEventAt = Date()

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
                    isReplyAskingForStep = true

                    // Reading the partial JSON gets slower as it grows, so limit how often.
                    if Date().timeIntervalSince(lastUpdate) >= Self.streamUpdateInterval {
                        flush()
                        updateLiveEditPreview(name: name, argumentsJSON: argumentsJSON, access: turn.toolAccess)
                        lastUpdate = Date()
                    }

                case .toolCalls(let toolCalls):
                    isReplyAskingForStep = true
                    calls = toolCalls
                    outputLength += toolCalls.reduce(0) { $0 + $1.argumentsJSON.utf8.count }
                    countOutput(toolCalls.reduce(0) { $0 + $1.argumentsJSON.count })

                case .providerReply(let reply):
                    providerReply = reply

                case .usage(let newUsage):
                    usage = usage?.merging(newUsage) ?? newUsage

                case .reachedTokenLimit:
                    // Models on this Mac answer in up to 8K whatever the maximum is set to.
                    notice = turn.model.provider == .api
                        ? "The reply reached its length limit and may be incomplete. Send “continue”, or raise Maximum reply length in Settings → Responses if your model allows more."
                        : "The reply reached its length limit and may be incomplete. Send “continue” to have the model carry on."

                case .thinkingReachedLimit:
                    thinkingReachedLimit = true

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
                totalDuration: Date().timeIntervalSince(startDate),
                cachedInputTokens: usage?.cachedInputTokens,
                cacheWriteTokens: usage?.cacheWriteTokens,
                thinkingReachedLimit: thinkingReachedLimit
            )
        }

        return (calls, providerReply)
    }

    /// Explains an empty reply, which would otherwise look like it's still loading.
    /// - Parameter afterSteps: Whether the agent used tools in this turn before this reply.
    private func finishReply(_ assistantID: LLMMessage.ID, afterSteps: Bool = false) {
        currentAssistantMessageID = nil

        guard let message = messages.first(where: { $0.id == assistantID }) else {
            return
        }

        let parts = ReasoningText.split(message.content)

        guard parts.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }

        let didThink = parts.reasoning != nil || message.reasoning?.isEmpty == false

        // The work was done; the model only left out its closing words, as some do after
        // making a file or their last edit. That isn't a failed turn, and calling it one also
        // held back any messages waiting to be sent.
        if afterSteps, !didThink {
            if let index = messages.firstIndex(where: { $0.id == assistantID }) {
                removeMessages(from: index)
            }

            notice = "The agent finished without a closing message."
            return
        }

        turnError = didThink
            ? "The model finished thinking but didn’t write an answer. Try again, choose a lower Intelligence, or raise Maximum reply length in Settings → Responses."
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
                let (result, stalled) = await runSubAgents(call, turn: turn, resultLimit: resultLimit)

                guard isCurrent(turn.id) else {
                    return nil
                }

                addToolResult(result, callID: call.id, to: &turn)

                if let stalled {
                    // The rest of this step would only wait on the same server.
                    turn.stalled = stalled
                    return []
                }

                continue
            }

            // The web doesn't touch the project, so it works in any chat and any mode.
            if WebAccess.toolNames.contains(call.name) {
                let result = turn.options.canBrowseWeb
                    ? await WebAccess.run(call, characterLimit: resultLimit, search: turn.searchMethod)
                    : NetworkWatcher.shared.isOnline
                        ? "Error: web access is turned off in Settings › Agent."
                        : "Error: there’s no internet connection, so the web can’t be reached. Answer from what you know, and say it may be out of date."

                guard isCurrent(turn.id) else {
                    return nil
                }

                addToolResult(result, callID: call.id, to: &turn)
                continue
            }

            // Background commands belong to the chat, so it answers these.
            if call.name == BackgroundCommandTools.readToolName || call.name == BackgroundCommandTools.stopToolName {
                addToolResult(backgroundToolResult(for: call, limit: resultLimit), callID: call.id, to: &turn)
                continue
            }

            // A question for the user. The turn waits for the answer, whatever the mode.
            if call.name == UserQuestions.toolName {
                if let question = UserQuestions.parse(argumentsJSON: call.argumentsJSON) {
                    undecided.append(.question(QuestionProposal(toolCallID: call.id, question: question)))
                } else {
                    addToolResult(UserQuestions.invalidText, callID: call.id, to: &turn)
                }

                continue
            }

            // A document for the user. It doesn't touch the project, so it works in any chat
            // and any mode.
            if call.name == DocumentTools.toolName {
                let made = Self.makeDocument(for: call)
                addToolResult(made.result, callID: call.id, attachments: made.document.map { [$0] }, to: &turn)
                continue
            }

            // A tool on one of the user's MCP servers. It works in any chat.
            if ExternalToolSpec.isExternal(call.name) {
                guard let tool = turn.options.externalTools.first(where: { $0.name == call.name }) else {
                    addToolResult("Error: '\(call.name)' isn’t available in this turn.", callID: call.id, to: &turn)
                    continue
                }

                // Switching to Ask or Plan partway through takes effect right away.
                guard agentMode.toolAccess == .full || tool.isReadOnly else {
                    addToolResult("Error: '\(call.name)' can change things, and the current mode is read-only. Describe what you'd do instead.", callID: call.id, to: &turn)
                    continue
                }

                let isAllowed = tool.isReadOnly || agentMode == .auto
                    || MCPServerStore.all().first { $0.id == tool.serverID }?.alwaysAllowedTools.contains(tool.toolName) == true

                // Like a command, it waits for anything before it that's waiting.
                guard isAllowed, undecided.isEmpty else {
                    undecided.append(.external(ExternalToolProposal(toolCallID: call.id, tool: tool, argumentsJSON: call.argumentsJSON)))
                    continue
                }

                let result = await MCPRegistry.shared.call(tool, argumentsJSON: call.argumentsJSON)

                guard isCurrent(turn.id) else {
                    return nil
                }

                addToolResult(Self.clipped(result, limit: resultLimit), callID: call.id, to: &turn)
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
            let work = Task.detached(priority: .userInitiated) {
                ProjectAgentTools.execute(
                    name: call.name,
                    argumentsJSON: call.argumentsJSON,
                    toolCallID: call.id,
                    context: projectContext,
                    access: access,
                    maxResultCharacters: resultLimit
                )
            }
            // Stop ends a long search too, rather than leaving it to finish unseen.
            let result = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }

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

            case .pendingMove(let proposal):
                // Deleting and moving follow the same rules as editing.
                if agentMode.autoApplyEdits && undecided.isEmpty {
                    applyMove(proposal, to: &turn)
                } else {
                    undecided.append(.move(proposal))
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

                if proposal.runsInBackground {
                    addToolResult(startInBackground(proposal, context: projectContext), callID: call.id, to: &turn)
                    continue
                }

                let commandResult = await runCommand(
                    proposal.command,
                    timeout: proposal.timeout,
                    workingDirectoryPath: projectContext.rootPath,
                    bookmarkData: projectContext.bookmarkData
                )

                guard isCurrent(turn.id) else {
                    keepOutput(of: commandResult, limit: resultLimit) { $0.toolCallID == call.id }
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

    // MARK: - Documents

    /// Makes the document a `create_document` call asks for: what the model is told, and the
    /// document to show in the chat, unless it couldn't be made.
    static func makeDocument(for call: ToolCallRequest) -> (result: String, document: MessageAttachment?) {
        switch DocumentTools.parse(argumentsJSON: call.argumentsJSON) {
        case .failure(let error):
            return (error.message, nil)
        case .success(let request):
            do {
                let rendered = try DocumentRenderer.render(request)
                let name = DocumentTools.fileName(for: request.title, format: request.format)
                let result = DocumentTools.resultText(
                    fileName: name,
                    format: request.format,
                    pageCount: rendered.pageCount,
                    byteCount: rendered.data.count
                )

                return (result, MessageAttachment(kind: .document, name: name, mimeType: request.format.mimeType, data: rendered.data))
            } catch {
                return ("Error: \(error.localizedDescription)", nil)
            }
        }
    }

    // MARK: - Background commands

    /// Starts a command and leaves it running. The agent gets its ID back at once.
    private func startInBackground(_ proposal: ProjectCommandProposal, context: ProjectAgentContext) -> String {
        backgroundCount += 1
        let command = BackgroundCommand(id: "bg\(backgroundCount)", command: proposal.command)

        command.onChange = { [weak self] in
            Task { @MainActor [weak self] in self?.scheduleBackgroundRefresh() }
        }

        do {
            try command.start(workingDirectoryPath: context.rootPath, bookmarkData: context.bookmarkData)
        } catch {
            return "Error: couldn't start the command: \(error.localizedDescription)"
        }

        runningInBackground[command.id] = command
        refreshBackgroundCommands()

        return "Started in the background as \(command.id). It keeps running while you work. Read its output with \(BackgroundCommandTools.readToolName)(id: \"\(command.id)\"), and stop it with \(BackgroundCommandTools.stopToolName) when it's no longer needed."
    }

    private func backgroundToolResult(for call: ToolCallRequest, limit: Int) -> String {
        guard let id = BackgroundCommandTools.id(in: call.argumentsJSON), let command = runningInBackground[id] else {
            let known = runningInBackground.keys.sorted()
            return "Error: there's no background command with that ID." + (known.isEmpty ? "" : " These exist: \(known.joined(separator: ", ")).")
        }

        if call.name == BackgroundCommandTools.stopToolName {
            return command.stop() ? "Stopping \(id)." : "\(id) had already ended."
        }

        return command.read(onlyNew: !BackgroundCommandTools.readsAll(call.argumentsJSON), limit: limit)
    }

    /// Stops one command left running, as its stop button in Background tasks does.
    func stopBackgroundCommand(_ id: String) {
        runningInBackground[id]?.stop()
    }

    /// Stops every command left running, as Stop all tasks does, and when the chat closes.
    func stopAllBackgroundCommands() {
        runningInBackground.values.forEach { $0.stop() }
    }

    /// Output arrives many times a second. The panel only needs to keep up about twice a second.
    private func scheduleBackgroundRefresh() {
        guard !isBackgroundRefreshScheduled else {
            return
        }

        isBackgroundRefreshScheduled = true

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            self?.isBackgroundRefreshScheduled = false
            self?.refreshBackgroundCommands()
        }
    }

    private func refreshBackgroundCommands() {
        let snapshots = runningInBackground.values
            .map(\.snapshot)
            .sorted { $0.startedAt < $1.startedAt }

        if snapshots != backgroundCommands {
            backgroundCommands = snapshots
        }
    }

    /// A tool's result, cut to the limit if it's longer.
    private static func clipped(_ text: String, limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "\n… [result shortened to fit the context window]" : text
    }

    // MARK: - Helper agents

    /// Runs the helper agents a `run_agents` call asks for, all at once, and returns their
    /// reports for the agent. Stopping the turn stops them too.
    /// - Returns: What the agent gets back, and why the helpers gave up if they couldn't get
    ///   through for minutes.
    private func runSubAgents(
        _ call: ToolCallRequest,
        turn: AgentTurn,
        resultLimit: Int
    ) async -> (result: String, stalled: String?) {
        guard turn.options.canRunAgents, turn.model.provider == .api, let projectContext = turn.projectContext else {
            return ("Error: helper agents aren’t available here. Do the work yourself.", nil)
        }

        let assignments = SubAgents.assignments(argumentsJSON: call.argumentsJSON)

        guard !assignments.isEmpty else {
            return ("Error: \(SubAgents.toolName) needs a list of agents, each with a title and a task.", nil)
        }

        // Helpers think less, so they finish sooner, and they can't start helpers of their own.
        var options = turn.options

        if options.intelligence.effort > .medium {
            options.applyIntelligencePreset(.medium)
        }

        options.canRunAgents = false
        options.canGenerateImages = false
        options.canBrowseWeb = false
        // Helpers work alone: no questions for the user, and no tools from outside the app.
        options.externalTools = []

        let runner = SubAgentRunner(model: turn.model, options: options, context: projectContext, resultLimit: resultLimit)
        let ids = assignments.indices.map { "\(call.id)-\($0)" }
        let start = Date()
        let chatID = activeItemID
        // A helper that was cut short last time carries on from what it had read.
        let checkpoints = assignments.map { HelperCheckpoints.take(chat: chatID, title: $0.title) }
        subAgents = zip(ids, assignments).map { SubAgentStatus(id: $0, title: $1.title, startedAt: start) }

        let outcomes = await withTaskGroup(of: (Int, SubAgents.Outcome).self) { group in
            for (index, assignment) in assignments.enumerated() {
                let id = ids[index]
                let checkpoint = checkpoints[index]

                group.addTask {
                    let outcome = await runner.run(assignment, resuming: checkpoint) { progress in
                        await self.updateSubAgent(id) { $0.progress = progress }
                    }

                    return (index, outcome)
                }
            }

            var outcomes = [SubAgents.Outcome?](repeating: nil, count: assignments.count)

            for await (index, outcome) in group {
                outcomes[index] = outcome
                updateSubAgent(ids[index]) { $0.report = outcome.report }
            }

            return outcomes.compactMap(\.self)
        }

        // Whatever was cut short is kept for next time: by a failing connection, or by Stop.
        var resumable: Set<String> = []

        for outcome in outcomes where outcome.report.status != .done {
            if let checkpoint = outcome.checkpoint {
                HelperCheckpoints.save(checkpoint, chat: chatID, title: outcome.report.title)
                resumable.insert(SubAgents.key(for: outcome.report.title))
            }
        }

        let result = SubAgents.resultText(outcomes.map(\.report), resumable: resumable)

        if isCurrent(turn.id) {
            // The chat keeps the reports once they're added, and the panel reads them from there.
            subAgents = []
        } else if let stopped = messages.first(where: { $0.toolCallID == call.id && $0.content == ToolOutcome.cancelledMessage }) {
            // Stopped while they worked. The reports that were finished, and which helpers can
            // carry on, replace the bare "cancelled", so going on doesn't start them all again.
            updateMessage(stopped.id) { $0.content = result }
            saveContext()
        }

        return (result, outcomes.lazy.compactMap(\.stalled).first)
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
        attachments: [MessageAttachment]? = nil,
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
            diffMovedFromPath: edit?.movedFrom,
            attachments: attachments
        )

        appendMessage(toolMessage)
        turn.requestMessages.append(toolMessage)
    }

    // MARK: - Pictures

    /// Draws a picture for `generate_image` and adds it to the chat.
    private func generateImage(for call: ToolCallRequest, turn: inout AgentTurn) async {
        guard let connection = turn.imageConnection else {
            addToolResult(
                "Error: pictures can’t be drawn in this chat. Only a chat with a Google or OpenAI model draws, with its own connection; other connections are never used. Tell the user you can’t draw here, and offer a detailed description of the picture instead.",
                callID: call.id,
                to: &turn
            )
            return
        }

        guard var request = ImageGeneration.Request(argumentsJSON: call.argumentsJSON) else {
            addToolResult("Error: generate_image needs a prompt describing the picture.", callID: call.id, to: &turn)
            return
        }

        if request.editsLastImage {
            request.sourceImage = latestImage()
        }

        // Low draws small and quick, Medium bigger, and High and Max the biggest and best.
        request.preference = ImageGeneration.Preference(intelligence: turn.options.intelligence)

        var busyRetries = 0
        var networkRetries = 0
        /// When the network first failed for this picture.
        var networkFailingSince: Date?

        while true {
            do {
                let drawing = try await ImageGeneration.generate(request, with: connection)

                guard isCurrent(turn.id) else {
                    return
                }

                if Self.isRetryNotice(notice) || notice?.hasPrefix(Self.busyPictureNotice) == true {
                    notice = nil
                }

                addToolResult(
                    ImageGeneration.resultText(for: drawing, request: request),
                    callID: call.id,
                    attachments: drawing.images,
                    to: &turn
                )
                return
            } catch let busy as ImageGeneration.Busy where busyRetries < Self.busyPictureRetries && isCurrent(turn.id) {
                // Drawing often hits a limit for the minute, like Vertex AI's "Resource
                // exhausted". Waiting a little usually fixes it, so the picture is tried again
                // before it's marked as failed.
                busyRetries += 1
                let delay = busy.retryAfter.map { min(max($0, 2), 60) } ?? Self.busyPictureDelays[busyRetries - 1]

                let reason = busy.isLimit
                    ? "\(connection.isOpenAI ? "OpenAI" : "Google")’s limit on pictures per minute was reached."
                    : "\(connection.isOpenAI ? "OpenAI" : "Google")’s image service is busy."

                guard (try? await countDown(delay, turnID: turn.id, notice: { "\(Self.busyPictureNotice) \(reason) Trying the picture again in \($0)s (attempt \(busyRetries + 1))…" })) != nil else {
                    return
                }
            } catch where NetworkRetry.isTransient(error) && isCurrent(turn.id)
                && Date().timeIntervalSince(networkFailingSince ?? Date()) < NetworkRetry.patience {
                networkRetries += 1
                networkFailingSince = networkFailingSince ?? Date()

                // The network is tried again for a few minutes before the picture is marked
                // as failed.
                if !NetworkWatcher.shared.isOnline {
                    notice = "No internet connection. Waiting for it to come back…"
                    let left = NetworkRetry.patience - Date().timeIntervalSince(networkFailingSince ?? Date())

                    guard let isBack = try? await NetworkWatcher.shared.waitUntilOnline(timeout: left), isCurrent(turn.id) else {
                        return
                    }

                    notice = isBack ? "Back online. Trying again…" : nil
                    continue
                }

                let delay = NetworkRetry.delay(beforeRetry: networkRetries)

                guard (try? await countDown(delay, turnID: turn.id, notice: { "\(Self.retryNoticePrefix) Trying the picture again in \($0)s (attempt \(networkRetries + 1))…" })) != nil else {
                    return
                }
            } catch {
                guard isCurrent(turn.id) else {
                    return
                }

                if notice?.hasPrefix(Self.busyPictureNotice) == true {
                    notice = nil
                }

                addToolResult("Error: the picture couldn’t be drawn. \(error.localizedDescription)", callID: call.id, to: &turn)
                return
            }
        }
    }

    private static let busyPictureNotice = "Waiting to draw."
    private static let busyPictureRetries = 5
    /// About two minutes in all, enough for a limit per minute to reset.
    private static let busyPictureDelays: [TimeInterval] = [5, 10, 20, 30, 45]

    /// Waits, showing how long is left. Throws if the turn is stopped.
    private func countDown(_ seconds: TimeInterval, turnID: UUID, notice text: (Int) -> String) async throws {
        for remaining in stride(from: max(Int(seconds.rounded()), 1), to: 0, by: -1) {
            guard isCurrent(turnID) else {
                throw CancellationError()
            }

            notice = text(remaining)
            try await Task.sleep(for: .seconds(1))
        }

        guard isCurrent(turnID) else {
            throw CancellationError()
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

    private func applyEdit(_ proposal: ProjectFileEditProposal, note: String? = nil, to turn: inout AgentTurn) {
        applyFileChange(callID: proposal.toolCallID, note: note, to: &turn) {
            ProjectAgentTools.applyEdit(proposal, context: $0)
        }
    }

    private func applyMove(_ proposal: ProjectFileMoveProposal, to turn: inout AgentTurn) {
        applyFileChange(callID: proposal.toolCallID, to: &turn) {
            ProjectAgentTools.applyMove(proposal, context: $0)
        }
    }

    /// Makes an approved change to a file, and records what really changed with its result.
    private func applyFileChange(
        callID: String,
        note: String? = nil,
        to turn: inout AgentTurn,
        _ change: (ProjectAgentContext) -> ProjectAgentTools.EditWriteResult
    ) {
        guard var context = turn.projectContext else {
            return
        }

        let result = writeWithRecovery(context: &context, change)
        // Later steps in this turn need the new folder permission too.
        turn.projectContext = context

        if case .applied(let edit) = result {
            addToolResult(note.map { result.message + "\n\n" + $0 } ?? result.message, callID: callID, edit: edit, to: &turn)
        } else {
            addToolResult(result.message, callID: callID, to: &turn)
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
            return .failure("Nothing was changed: Mayu Echo needs write access to this folder. Re-add the project folder in the sidebar to grant access, then try again.")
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

    /// Undoes one part of an edit the agent made, as Cursor lets you, and keeps the rest. The
    /// model is told which part went back.
    ///
    /// - Returns: The edit as it is now, or nil if nothing was undone.
    @discardableResult
    func undoPart(_ hunk: LineDiff.Hunk, of hunks: [LineDiff.Hunk], in message: LLMMessage) -> LLMMessage? {
        guard hunks.count > 1,
              let path = message.diffPath,
              let original = message.diffOriginalContent,
              let current = message.diffProposedContent,
              message.diffMovedFromPath == nil,
              let projectPath = activeProjectPath else {
            return nil
        }

        let remaining = LineDiff.applying(Set(hunks.map(\.id)).subtracting([hunk.id]), of: hunks, to: original)
        var context = ProjectAgentContext(rootPath: projectPath, bookmarkData: activeProjectBookmarkData)
        // Only if the file is still as the agent left it.
        let proposal = ProjectFileEditProposal(
            id: UUID(),
            path: path,
            originalContent: current,
            proposedContent: remaining,
            toolCallID: message.toolCallID ?? UUID().uuidString
        )
        let result = writeWithRecovery(context: &context) {
            ProjectAgentTools.applyEdit(proposal, context: $0)
        }

        switch result {
        case .applied:
            updateMessage(message.id) { message in
                message.content += "\n\nThe user undid one part of this change (\(hunk.title) in your version), so that part is back as it was. The rest of the change stays."
                message.diffProposedContent = remaining
            }
            saveContext()
            return messages.first { $0.id == message.id }

        case .conflict:
            notice = "\((path as NSString).lastPathComponent) has changed since this edit, so that part wasn’t undone. Undo the newer edits first."
            return nil

        case .permissionDenied, .failure:
            notice = result.message
            return nil
        }
    }

    /// Undoes a change the agent made to a file: an edit by writing the captured "before"
    /// content back to disk, a delete by writing the file again, and a move by moving the file
    /// back. Creating a file has no before-state, so undoing that is refused rather than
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
        let callID = message.toolCallID ?? UUID().uuidString
        let name = (path as NSString).lastPathComponent
        let result: ProjectAgentTools.EditWriteResult
        let outcome: String
        let conflict: String

        if let movedFrom = message.diffMovedFromPath {
            // Only if it's still the file that was moved, and nothing has taken its old place.
            let moveBack = ProjectFileMoveProposal(
                id: UUID(),
                path: path,
                destination: movedFrom,
                content: original,
                toolCallID: callID
            )
            result = writeWithRecovery(context: &context) {
                ProjectAgentTools.applyMove(moveBack, context: $0)
            }
            outcome = "The file was moved back to where it was."
            conflict = "\(name) has changed since it was moved, or its old place has been taken, so it wasn’t moved back. Undo the newer changes first."
        } else {
            // After a delete there's no file, and the edit is only made if that's still so.
            let restoreProposal = ProjectFileEditProposal(
                id: UUID(),
                path: path,
                originalContent: message.diffProposedContent,
                proposedContent: original,
                toolCallID: callID
            )
            result = writeWithRecovery(context: &context) {
                ProjectAgentTools.applyEdit(restoreProposal, context: $0)
            }

            if message.diffProposedContent == nil {
                outcome = "The file was put back."
                conflict = "There’s a file named \(name) there again, so the deleted one wasn’t put back."
            } else {
                outcome = "The file was restored to its previous contents."
                conflict = "\(name) has changed since this edit, so it wasn’t undone. Undo the newer edits first."
            }
        }

        switch result {
        case .applied:
            // Mark the row as reverted so it stops offering undo and reads correctly in history.
            updateMessage(message.id) { message in
                message.content = "The user undid this change. \(outcome)"
                message.diffOriginalContent = nil
                message.diffProposedContent = nil
                message.diffPath = nil
                message.diffMovedFromPath = nil
            }
            saveContext()
            return true

        case .conflict:
            notice = conflict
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
            if let items = try? modelContext.fetch(FetchDescriptor<Item>()) {
                Item.setBookmark(bookmark, forProjectAt: projectPath, in: items)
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

    /// Accepts only some parts of a proposed edit, as Cursor lets you. The rest of the file is
    /// left as it was, and the model is told which parts weren't made.
    func approve(_ proposal: PendingToolProposal, keeping kept: Set<LineDiff.Hunk.ID>, of hunks: [LineDiff.Hunk]) {
        guard case .edit(let edit) = proposal, kept.count < hunks.count else {
            approve(proposal)
            return
        }

        guard !kept.isEmpty else {
            reject(proposal)
            return
        }

        let skipped = hunks.filter { !kept.contains($0.id) }.map(\.title)
        partialEdits[edit.id] = PartialEdit(
            content: LineDiff.applying(kept, of: hunks, to: edit.originalContent),
            note: "The user kept \(kept.count) of \(hunks.count) parts of this change. These weren't made: \(skipped.joined(separator: ", ")) (line numbers in your proposed version). The file now has only the parts that were kept. Don't make the others again unless the user asks."
        )
        decide(
            [proposal],
            approved: true,
            outcome: ApprovalOutcome(text: "Accepted \(kept.count) of \(hunks.count)", isApproved: true)
        )
    }

    /// Answers the agent's question with the choices picked and anything the user wrote.
    func answer(_ proposal: PendingToolProposal, choices: [String], note: String) {
        guard case .question(let question) = proposal else {
            return
        }

        answers[question.id] = UserQuestions.answerText(choices: choices, note: note)
        decide([proposal], approved: true)
    }

    /// Rejects a proposed edit or command. Nothing happens, and the model is told so.
    func reject(_ proposal: PendingToolProposal) {
        decide([proposal], approved: false)
    }

    /// Decides every pending file change at once: edits, deletes, and moves. Commands are left
    /// out on purpose: each one should be read before it runs.
    func decideAllEdits(approved: Bool) {
        decide(pendingProposals.filter(\.isEdit), approved: approved)
    }

    /// - Parameter outcome: What to say was decided, if not the usual words for it.
    private func decide(_ proposals: [PendingToolProposal], approved: Bool, outcome: ApprovalOutcome? = nil) {
        let ids = Set(proposals.map(\.id))
        let batch = pendingProposals.filter { ids.contains($0.id) }

        guard let turnID = pausedTurn?.turn.id, !batch.isEmpty else {
            return
        }

        // Remove these right away so a double-click can't approve something twice.
        pendingProposals.removeAll { ids.contains($0.id) }

        if pendingProposals.isEmpty {
            show(outcome ?? ApprovalOutcome(of: batch, approved: approved))
        }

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

    private func show(_ outcome: ApprovalOutcome) {
        approvalOutcome = outcome

        Task { [weak self] in
            try? await Task.sleep(for: Self.approvalOutcomeTime)

            if self?.approvalOutcome?.id == outcome.id {
                self?.clearApprovalOutcome()
            }
        }
    }

    private func clearApprovalOutcome() {
        if approvalOutcome != nil {
            approvalOutcome = nil
        }
    }

    private func apply(_ proposal: PendingToolProposal, approved: Bool, turnID: UUID) async {
        guard var paused = pausedTurn else {
            return
        }

        switch proposal {
        case .edit(let edit):
            if approved, let partial = partialEdits.removeValue(forKey: edit.id) {
                // Written as it is: the parts left out aren't re-applied from the original request.
                let kept = ProjectFileEditProposal(
                    id: edit.id,
                    path: edit.path,
                    originalContent: edit.originalContent,
                    proposedContent: partial.content,
                    toolCallID: edit.toolCallID
                )
                applyEdit(kept, note: partial.note, to: &paused.turn)
            } else if approved {
                applyEdit(edit, to: &paused.turn)
            } else {
                addToolResult(
                    "\(ToolOutcome.rejectedPrefix) this change. The file was not modified.",
                    callID: edit.toolCallID,
                    to: &paused.turn
                )
            }

        case .move(let move):
            if approved {
                applyMove(move, to: &paused.turn)
            } else {
                addToolResult(
                    "\(ToolOutcome.rejectedPrefix) this change. The file was not \(move.destination == nil ? "deleted" : "moved").",
                    callID: move.toolCallID,
                    to: &paused.turn
                )
            }

        case .question(let proposal):
            let answer = approved ? answers.removeValue(forKey: proposal.id) : nil
            addToolResult(answer ?? UserQuestions.skippedText, callID: proposal.toolCallID, to: &paused.turn)

        case .external(let proposal):
            if approved {
                let result = await MCPRegistry.shared.call(proposal.tool, argumentsJSON: proposal.argumentsJSON)

                guard isCurrent(turnID) else {
                    return
                }

                let limit = min(
                    ProjectAgentTools.maxToolResultCharacters,
                    max(2_000, paused.turn.model.workingContextLength)
                )
                addToolResult(Self.clipped(result, limit: limit), callID: proposal.toolCallID, to: &paused.turn)
            } else {
                addToolResult(
                    "\(ToolOutcome.rejectedPrefix) using \(proposal.tool.toolName) on \(proposal.tool.serverName).",
                    callID: proposal.toolCallID,
                    to: &paused.turn
                )
            }

        case .command(let command) where approved && command.runsInBackground:
            if let context = paused.turn.projectContext {
                addToolResult(startInBackground(command, context: context), callID: command.toolCallID, to: &paused.turn)
            }

        case .command(let command):
            if approved {
                let result = await runCommand(
                    command.command,
                    timeout: command.timeout,
                    workingDirectoryPath: paused.turn.projectContext?.rootPath,
                    bookmarkData: paused.turn.projectContext?.bookmarkData
                )

                let limit = min(
                    ProjectAgentTools.maxToolResultCharacters,
                    max(2_000, paused.turn.model.workingContextLength)
                )

                // Stopped or switched chats while the command was running.
                guard isCurrent(turnID) else {
                    keepOutput(of: result, limit: limit) { $0.toolCallID == command.toolCallID }
                    return
                }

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

    /// Whether the agent edited, deleted, or moved files in response to this message. If so,
    /// the safe way to change or redo it is to restore its checkpoint, which also undoes that.
    func hasFileEdits(after messageID: LLMMessage.ID) -> Bool {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else {
            return false
        }

        return messages[index...].contains { $0.diffPath != nil }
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
        var skipped = preview.conflicts.map(\.location)

        if let projectPath = activeProjectPath {
            var context = ProjectAgentContext(rootPath: projectPath, bookmarkData: activeProjectBookmarkData)

            for restoration in preview.restorable {
                var result = ProjectAgentTools.restore(restoration, context: context)

                if result == .permissionDenied, let freshContext = reauthorize(context) {
                    context = freshContext
                    result = ProjectAgentTools.restore(restoration, context: context)
                }

                let name = (restoration.location as NSString).lastPathComponent

                switch result {
                case .restored:
                    restoredCount += 1
                case .skipped:
                    skipped.append(restoration.location)
                case .permissionDenied:
                    notice = "Couldn’t restore \(name) because Mayu Echo can’t write to this folder. The chat was kept."
                    return nil
                case .failed(let reason):
                    notice = "Couldn’t restore \(name): \(reason) The chat was kept."
                    return nil
                }
            }
        }

        let removedMessage = messages[index]
        removeMessages(from: index)
        // A helper that carried on would work from what's just been undone.
        HelperCheckpoints.clear(chat: activeItemID)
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
            notice = "There’s nothing to summarize yet."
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
                guard let self, self.currentTurnID == turnID else {
                    return
                }

                self.endTurn(turnID, error: error)
                self.failedToSummarize = self.turnError != nil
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

    // MARK: - Code in the file editor

    /// How the file editor writes code with this chat's model.
    var codeAssistant: CodeAssistant {
        CodeAssistant(
            complete: { [weak self] request in
                try await self?.suggestCode(for: request) ?? ""
            },
            edit: { [weak self] request in
                guard let self else {
                    throw CancellationError()
                }

                return try await self.editCode(for: request)
            },
            busyReason: codeAssistBusyReason,
            owner: ObjectIdentifier(self)
        )
    }

    /// Why the editor can't use the model now, or nil if it can. A model on this Mac writes
    /// one reply at a time, so it waits for the chat's. API models each get their own
    /// connection, so they can work alongside the agent.
    var codeAssistBusyReason: String? {
        selectedModel.provider != .api && isGenerating
            ? "The model on this Mac is busy with the chat’s reply."
            : nil
    }

    /// What comes next at the editor's cursor, or "" for nothing.
    func suggestCode(for request: CodeAssist.CompletionRequest) async throws -> String {
        guard codeAssistBusyReason == nil else {
            return ""
        }

        var options = generationOptions
        options.intelligence = .low
        // A suggestion that comes after a long think is too late to be useful.
        options.allowsThinking = false
        // Enough for a few lines, and any brief thinking first.
        options.maxTokens = min(options.maxTokens, 2_048)

        do {
            let reply = try await generateText(
                CodeAssist.completionMessages(for: request),
                model: selectedModel,
                options: options,
                engine: codeAssistEngine(.suggestions)
            )

            return CodeAssist.cleanedCompletion(reply, for: request)
        } catch LLMEngineError.emptyResponse {
            return ""
        }
    }

    /// New code for the editor's selected lines, or for its cursor (⌘K).
    func editCode(for request: CodeAssist.EditRequest) async throws -> String {
        if let reason = codeAssistBusyReason {
            throw LLMEngineError.apiError(reason)
        }

        guard request.selection.count <= CodeAssist.selectionLimit else {
            throw LLMEngineError.apiError("That’s too much to rewrite at once. Select fewer lines.")
        }

        var options = generationOptions
        options.intelligence = .low
        options.maxTokens = min(options.maxTokens, LLMGenerationOptions.Intelligence.medium.generationPreset.maxTokens)

        let reply = try await generateText(
            CodeAssist.editMessages(for: request),
            model: selectedModel,
            options: options,
            engine: codeAssistEngine(.edits)
        )

        let code = CodeAssist.cleanedEdit(reply, for: request)

        guard !code.isEmpty else {
            throw LLMEngineError.emptyResponse
        }

        return code
    }

    private enum CodeAssistUse {
        case suggestions
        case edits
    }

    /// API models get their own connections, one for suggestions and one for edits, so
    /// neither cuts off the agent or the other. Models on this Mac go through the chat's own,
    /// where the chat's next reply takes over from them.
    private var codeAssistEngines: [CodeAssistUse: LocalAIEngineRouter] = [:]

    private func codeAssistEngine(_ use: CodeAssistUse) -> LocalAIEngineRouter {
        guard selectedModel.provider == .api else {
            return engine
        }

        if let existing = codeAssistEngines[use] {
            return existing
        }

        let router = LocalAIEngineRouter.forSession()
        codeAssistEngines[use] = router
        return router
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
        options: LLMGenerationOptions,
        engine: LocalAIEngineRouter? = nil
    ) async throws -> String {
        willUse(model)

        defer {
            // A summary is part of a turn, which frees the model when it ends.
            if !isGenerating {
                unloadModelIfNeeded(after: Self.sideRequestUnloadDelay)
            }
        }

        let stream = await (engine ?? self.engine).streamChat(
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
        // What has streamed so far stays in the chat.
        endLiveReply()
        currentTurnID = nil
        streamTask?.cancel()
        streamTask = nil
        subAgents = []
        approvalTasks.forEach { $0.cancel() }
        approvalTasks = []
        pausedTurn = nil
        pendingProposals = []
        clearApprovalOutcome()
        live.commandOutput = ""
        // What was approved or answered for those goes with them. A part-accepted edit holds
        // a whole file.
        partialEdits = [:]
        answers = [:]
        liveEditPreview = nil
        liveCommand = nil
        isCompacting = false

        // Nothing is being tried again any more.
        if Self.isRetryNotice(notice) || notice?.hasPrefix(Self.busyPictureNotice) == true {
            notice = nil
        }

        // Only when there's something to stop. This runs on every chat switch, and would
        // otherwise end a commit message that's still being written.
        if isGenerating {
            Task {
                await engine.cancel()
            }
        }

        let wasGenerating = isGenerating
        cleanupEmptyAssistantPlaceholder()
        resolveInterruptedToolCalls()
        isGenerating = false
        clearNextStepMarks()

        // Stopping ends the turn here, so `endTurn` doesn't get to do this.
        if wasGenerating {
            unloadModelIfNeeded()
        }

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

        // Connections that follow their server's list ask it again once the list is old. A
        // change posts `APIProviderCatalog.didChange`, which brings the new models here.
        Task { await ServerModelRefresher.shared.refreshIfStale() }

        modelRefreshTask?.cancel()
        modelRefreshTask = Task { [weak self, engine] in
            // Asked for twice in a row as a chat opens. The first is cancelled before it starts,
            // so the models' files are looked at once.
            guard !Task.isCancelled, let providerModels = try? await engine.availableModels(),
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
        activeItem?.modelID.flatMap { availableModels.model(savedAs: $0) }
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

    // MARK: - The reply being written

    /// Starts streaming a reply into `live`, from what its message has already.
    private func beginLiveReply(_ id: LLMMessage.ID) {
        // One that's still there, from a reply that was replaced, keeps its text first.
        if let reply = live.reply, reply.messageID != id {
            endLiveReply(reply.messageID)
        }

        let message = messages.first { $0.id == id }
        live.reply = LiveTurn.Reply(messageID: id, content: message?.content ?? "", reasoning: message?.reasoning)
        liveReplyHasAnswer = message.map { ReasoningText.hasAnswer($0.content) } ?? false
    }

    private func appendToLiveReply(_ id: LLMMessage.ID, text: String, reasoning: String) {
        guard var reply = live.reply, reply.messageID == id else {
            return
        }

        // Changed in a copy, then set once: one change for the views to follow.
        live.reply = nil
        reply.content += text

        if !reasoning.isEmpty {
            reply.reasoning = (reply.reasoning ?? "") + reasoning
        }

        live.reply = reply

        // The conversation lays a reply out differently once it has words, and the working
        // row and Tasks say "Writing the reply". The chat's copy catches up then, once.
        if !liveReplyHasAnswer, let content = live.reply?.content, ReasoningText.hasAnswer(content) {
            liveReplyHasAnswer = true
            syncLiveReply()
        }
    }

    /// Copies what has streamed into the chat's own copy of the message, and its storage.
    private func syncLiveReply() {
        guard let reply = live.reply,
              let message = messages.first(where: { $0.id == reply.messageID }),
              message.content != reply.content || message.reasoning != reply.reasoning else {
            return
        }

        updateMessage(reply.messageID) { message in
            message.content = reply.content
            message.reasoning = reply.reasoning
        }
    }

    /// Stops streaming into `live`, leaving the reply's text in the chat. With an ID, only if
    /// it's that reply.
    private func endLiveReply(_ id: LLMMessage.ID? = nil) {
        guard let reply = live.reply, id == nil || reply.messageID == id else {
            return
        }

        syncLiveReply()
        live.reply = nil
        liveReplyHasAnswer = false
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
        let summary = latest.isEmpty ? nil : AgentTodoList.latestSummary(in: messages)

        if todos != latest {
            todos = latest
        }

        if todoSummary != summary {
            todoSummary = summary
        }
    }

    private func cleanupEmptyAssistantPlaceholder() {
        guard let messageID = currentAssistantMessageID else {
            return
        }

        // Judged by all that has streamed into it, not the chat's copy, which may lag.
        endLiveReply(messageID)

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

        // Only the name a new chat starts with ("New chat 3"), never one the user chose,
        // like "New chat ideas".
        if Self.isPlaceholderTitle(activeItem.title) {
            activeItem.title = Self.titlePreview(from: prompt)
        }
    }

    nonisolated static func isPlaceholderTitle(_ title: String) -> Bool {
        title.wholeMatch(of: /New chat( \d+)?/) != nil
    }

    /// The start of a message, as its chat's name.
    nonisolated static func titlePreview(from prompt: String) -> String {
        let singleLinePrompt = prompt
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard singleLinePrompt.count > 48 else {
            return singleLinePrompt
        }

        let endIndex = singleLinePrompt.index(singleLinePrompt.startIndex, offsetBy: 48)
        var preview = singleLinePrompt[..<endIndex]

        // Ends on a whole word, unless the last one is so long that little would be left.
        if singleLinePrompt[endIndex] != " ",
           let lastSpace = preview.lastIndex(of: " "),
           preview.distance(from: preview.startIndex, to: lastSpace) >= 24 {
            preview = preview[..<lastSpace]
        }

        while let last = preview.last, last == " " || ",.;:–—-".contains(last) {
            preview.removeLast()
        }

        return preview + "…"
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
