import Foundation

/// The work in one chat, for the Background tasks section of its details: what's running now, and the
/// commands and helper agents that have finished.
nonisolated struct ChatTasks: Equatable, Sendable {
    struct Running: Identifiable, Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case agent
            case command
        }

        let id: String
        let kind: Kind
        /// The name of the work: the step the agent is on, what was asked, or the command.
        let title: String
        /// Nil if it isn't known yet.
        let startedAt: Date?
        /// Shown when the row is opened: what the agent is doing now and how far it has got.
        var details: [String] = []
        /// For a command: what it has printed so far.
        var output: String?
        var needsApproval = false
    }

    struct Finished: Identifiable, Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case command
            /// A helper agent, whose output is its report.
            case agent
        }

        let id: String
        let kind: Kind
        /// The command, or the helper's title.
        let title: String
        let output: String
        let status: ToolActivityStatus
        /// "12s". Nil if the result doesn't say.
        let duration: String?
    }

    /// A command running now.
    struct LiveCommand: Equatable, Sendable {
        let id: String
        let command: String
        let output: String
        let startedAt: Date
    }

    var running: [Running] = []
    /// Newest first.
    var finished: [Finished] = []
    /// What finished since the message being answered, while the agent is still working.
    /// Newest first.
    var finishedThisTurn: [Finished] = []

    var isEmpty: Bool {
        running.isEmpty && finished.isEmpty
    }

    /// Leaves out finished work, such as what the user has cleared.
    mutating func removeFinished(withIDs ids: Set<String>) {
        guard !ids.isEmpty else {
            return
        }

        finished.removeAll { ids.contains($0.id) }
        finishedThisTurn.removeAll { ids.contains($0.id) }
    }

    static let commandToolName = "run_terminal_command"
    /// The start of a background command's task ID, which its own stop button stops.
    static let backgroundTaskPrefix = "background:"

    static func make(
        messages: [LLMMessage],
        isWorking: Bool,
        progress: TurnProgress?,
        todos: [AgentTodo],
        liveCommand: LiveCommand?,
        needsApproval: Bool,
        subAgents: [SubAgentStatus] = [],
        backgroundCommands: [BackgroundCommand.Snapshot] = []
    ) -> ChatTasks {
        var tasks = ChatTasks()

        if isWorking {
            tasks.running.append(Running(
                id: "agent",
                kind: .agent,
                title: agentTitle(messages: messages, todos: todos),
                startedAt: progress?.startedAt,
                details: agentDetails(messages: messages, todos: todos, progress: progress, needsApproval: needsApproval),
                needsApproval: needsApproval
            ))
        }

        if let liveCommand {
            tasks.running.append(Running(
                id: liveCommand.id,
                kind: .command,
                title: liveCommand.command,
                startedAt: liveCommand.startedAt,
                output: liveCommand.output
            ))
        }

        // Helpers that are still working, then the ones that have reported. Once they all
        // have, their reports are in the chat and are read from there.
        for helper in subAgents where helper.report == nil {
            tasks.running.append(Running(
                id: helper.id,
                kind: .agent,
                title: helper.title,
                startedAt: helper.startedAt,
                details: helperDetails(helper.progress)
            ))
        }

        let reported = subAgents.compactMap { helper in
            helper.report.map { report in
                Finished(
                    id: helper.id,
                    kind: .agent,
                    title: report.title,
                    output: report.text,
                    status: status(of: report.status),
                    duration: duration(of: report.duration)
                )
            }
        }

        // Commands left running in the background, each with its own stop button. Once one
        // ends, it's listed with the finished work.
        for command in backgroundCommands where command.isRunning {
            tasks.running.append(Running(
                id: backgroundTaskPrefix + command.id,
                kind: .command,
                title: command.command,
                startedAt: command.startedAt,
                output: command.outputTail
            ))
        }

        let endedInBackground = backgroundCommands.filter { !$0.isRunning }.reversed().map { command in
            Finished(
                id: backgroundTaskPrefix + command.id,
                kind: .command,
                title: command.command,
                output: command.outputTail,
                status: command.wasStopped ? .cancelled : (command.exitCode == 0 ? .succeeded : .failed),
                duration: duration(of: (command.endedAt ?? Date()).timeIntervalSince(command.startedAt))
            )
        }

        tasks.finished = endedInBackground + reported + finishedTasks(in: messages)

        if isWorking {
            // The results after the message being answered, read the same way so they match.
            let turnStart = messages.lastIndex { $0.role == .user }.map { $0 + 1 } ?? 0
            tasks.finishedThisTurn = reported + finishedTasks(in: Array(messages[turnStart...]))
        }

        return tasks
    }

    static func helperDetails(_ progress: SubAgentRunner.Progress) -> [String] {
        var details = [progress.activity]

        if progress.steps > 0 {
            details.append(progress.steps == 1 ? "1 step" : "\(progress.steps) steps")
        }

        if progress.outputTokens > 0 {
            details.append("\(ContextBreakdown.shortCount(progress.outputTokens)) tokens written")
        }

        return details
    }

    private static func status(of status: SubAgents.Report.Status) -> ToolActivityStatus {
        switch status {
        case .done: return .succeeded
        case .failed: return .failed
        case .stopped: return .cancelled
        }
    }

    private static func duration(of seconds: TimeInterval) -> String {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        return seconds < 1 ? "<1s" : ElapsedTime.text(from: start, to: start.addingTimeInterval(seconds.rounded()))
    }

    // MARK: - The agent

    /// The step it's on, or else what was asked.
    static func agentTitle(messages: [LLMMessage], todos: [AgentTodo]) -> String {
        if let step = todos.first(where: { $0.status == .inProgress }) {
            return step.content
        }

        // Only the first line is read of what can be a long paste.
        let prompt = (messages.last { $0.role == .user }?.content ?? "")
            .drop(while: \.isWhitespace)
            .prefix { !$0.isNewline }
            .trimmingCharacters(in: .whitespaces)

        guard !prompt.isEmpty else {
            return "Working on your message"
        }

        return prompt.count > 160 ? String(prompt.prefix(160)) + "…" : prompt
    }

    static func agentDetails(
        messages: [LLMMessage],
        todos: [AgentTodo],
        progress: TurnProgress?,
        needsApproval: Bool
    ) -> [String] {
        var details: [String] = []

        if needsApproval {
            details.append("Waiting for your approval")
        } else if let last = messages.last, last.role == .assistant {
            let answered = Set(messages.compactMap(\.toolCallID))

            if let call = last.toolCalls?.first(where: { !answered.contains($0.id) }) {
                details.append(ToolCallSummary(call: call).activeTitle)
            } else if ReasoningText.hasAnswer(last.content) {
                details.append("Writing the reply…")
            } else {
                details.append("Thinking…")
            }
        } else {
            details.append("Thinking…")
        }

        if !todos.isEmpty {
            let done = todos.filter { $0.status == .completed }.count
            details.append("\(done) of \(todos.count) steps done")
        }

        if let tokens = progress?.outputTokens, tokens > 0 {
            details.append(tokens == 1 ? "1 token written" : "\(ContextBreakdown.shortCount(tokens)) tokens written")
        }

        return details
    }

    // MARK: - Finished work

    /// Commands the agent or the user ran in this chat, and helper agents, that have finished,
    /// newest first. Rejected commands are left out, since they never ran.
    static func finishedTasks(in messages: [LLMMessage]) -> [Finished] {
        var callNames: [String: String] = [:]

        for call in messages.lazy.flatMap({ $0.toolCalls ?? [] }) {
            callNames[call.id] = call.name
        }

        var groups: [[Finished]] = []

        for message in messages where message.role == .tool {
            switch message.toolCallID.map({ callNames[$0] }) {
            // A result without a call is a command the user ran.
            case nil, .some(commandToolName):
                if let entry = finishedCommand(from: message) {
                    groups.append([entry])
                }
            case .some(SubAgents.toolName):
                groups.append(finishedHelpers(from: message))
            default:
                continue
            }
        }

        // Newest first, keeping each call's helpers in their own order.
        return groups.reversed().flatMap(\.self)
    }

    /// The helpers in one `run_agents` result.
    private static func finishedHelpers(from message: LLMMessage) -> [Finished] {
        cached(message, parse: parsedHelpers)
    }

    private static func parsedHelpers(from message: LLMMessage) -> [Finished] {
        let callID = message.toolCallID ?? message.id.uuidString

        return SubAgents.reports(in: message.content).enumerated().map { index, report in
            Finished(
                id: "\(callID)-\(index)",
                kind: .agent,
                title: report.title,
                output: report.text,
                status: status(of: report.status),
                duration: report.duration
            )
        }
    }

    /// Parsing a result means parsing all its output, which can be long, and the panel is
    /// drawn again as a reply streams in. A result doesn't change once it's written, so
    /// each one is parsed once, keyed by the message and its length.
    nonisolated(unsafe) private static let cache: NSCache<NSString, Parsed> = {
        let cache = NSCache<NSString, Parsed>()
        cache.countLimit = 2_000
        cache.totalCostLimit = 32_000_000
        return cache
    }()

    private final class Parsed {
        let entries: [Finished]

        init(_ entries: [Finished]) {
            self.entries = entries
        }
    }

    private static func cached(_ message: LLMMessage, parse: (LLMMessage) -> [Finished]) -> [Finished] {
        let key = "\(message.id.uuidString)\u{1}\(message.content.utf8.count)" as NSString

        if let cached = cache.object(forKey: key) {
            return cached.entries
        }

        let entries = parse(message)
        cache.setObject(Parsed(entries), forKey: key, cost: message.content.utf8.count)
        return entries
    }

    private static func finishedCommand(from message: LLMMessage) -> Finished? {
        cached(message) { message in
            parsedCommand(from: message).map { [$0] } ?? []
        }.first
    }

    private static func parsedCommand(from message: LLMMessage) -> Finished? {
        // Still running, or never ran: there's no output block yet.
        TerminalOutput(content: message.content).map { terminal in
            Finished(
                id: message.toolCallID ?? message.id.uuidString,
                kind: .command,
                title: terminal.command,
                output: terminal.output,
                status: ToolActivityStatus(message: message),
                duration: duration(in: terminal.headline)
            )
        }
    }

    /// "12s" from "Terminal command finished with exit code 0 in 12.3s."
    static func duration(in headline: String) -> String? {
        guard let match = headline.firstMatch(of: #/(\d+(?:\.\d+)?)(ms|s)\b/#),
              let value = Double(match.1) else {
            return nil
        }

        let seconds = match.2 == "ms" ? value / 1_000 : value

        guard seconds >= 1 else {
            return "<1s"
        }

        let start = Date(timeIntervalSinceReferenceDate: 0)
        return ElapsedTime.text(from: start, to: start.addingTimeInterval(seconds.rounded()))
    }
}
