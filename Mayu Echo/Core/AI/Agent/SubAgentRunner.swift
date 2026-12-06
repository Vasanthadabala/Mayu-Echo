import Foundation

/// Runs one helper agent (see `SubAgents`) until it reports: it asks the model, runs the
/// read-only tools the model calls, and repeats. Several run at once, each with its own
/// engine, since an engine writes one reply at a time.
nonisolated struct SubAgentRunner: Sendable {
    struct Progress: Equatable, Sendable {
        /// What it's doing now, like "Reading ChatView.swift…".
        var activity = "Starting…"
        var steps = 0
        var outputTokens = 0
    }

    let model: LLMModel
    let options: LLMGenerationOptions
    let context: ProjectAgentContext
    /// The longest tool result, in characters.
    let resultLimit: Int

    /// Times a dropped connection is tried again in one step.
    private static let maximumRetries = 2
    /// Times a helper that stops short is asked to carry on (see `UnfinishedReply`).
    private static let maximumNudges = 2

    func run(
        _ assignment: SubAgents.Assignment,
        onProgress: @escaping @Sendable (Progress) async -> Void
    ) async -> SubAgents.Report {
        let start = Date()
        let engine = RemoteAPIEngine()
        let budget = ConversationHistory.inputBudget(
            contextLength: model.workingContextLength,
            maxResponseTokens: options.maxTokens
        )
        var messages = [
            LLMMessage(role: .system, content: SubAgents.systemPrompt(projectRoot: context.rootPath)),
            LLMMessage(role: .user, content: assignment.task)
        ]
        var progress = Progress()
        var outputCharacters = 0
        var nudges = 0

        func report(_ status: SubAgents.Report.Status, _ text: String) -> SubAgents.Report {
            SubAgents.Report(
                title: assignment.title,
                status: status,
                text: text,
                duration: Date().timeIntervalSince(start),
                steps: progress.steps
            )
        }

        await onProgress(progress)

        do {
            while true {
                try Task.checkCancellation()

                // Out of steps, it's asked for its report, with no tools to call.
                let isLastStep = progress.steps >= SubAgents.maximumSteps

                if isLastStep {
                    messages.append(LLMMessage(role: .user, content: SubAgents.reportNow))
                }

                var text = ""
                var calls: [ToolCallRequest] = []
                var providerReply: ProviderReply?
                var retries = 0

                while true {
                    do {
                        text = ""
                        calls = []
                        providerReply = nil

                        let stream = await engine.streamChat(
                            messages: ConversationHistory.fitted(messages, tokenBudget: budget),
                            model: model,
                            options: options,
                            toolAccess: isLastStep ? .none : .readOnly
                        )

                        for try await event in stream {
                            switch event {
                            case .token(let token):
                                text += token
                                outputCharacters += token.count
                            case .reasoning(let thinking):
                                outputCharacters += thinking.count
                            case .toolCalls(let toolCalls):
                                calls = toolCalls
                            case .providerReply(let reply):
                                providerReply = reply
                            case .usage, .toolCallProgress, .reachedTokenLimit, .completed:
                                break
                            }
                        }

                        break
                    } catch where NetworkRetry.isTransient(error) && retries < Self.maximumRetries {
                        retries += 1
                        try await Task.sleep(for: .seconds(NetworkRetry.delay(beforeRetry: retries)))
                    }
                }

                try Task.checkCancellation()

                progress.steps += 1
                progress.outputTokens = outputCharacters / 4

                var reply = LLMMessage(role: .assistant, content: text, toolCalls: calls.isEmpty ? nil : calls)
                reply.providerReply = providerReply
                messages.append(reply)

                guard !calls.isEmpty, !isLastStep else {
                    if !isLastStep, nudges < Self.maximumNudges, let nudge = UnfinishedReply.nudge(for: text) {
                        nudges += 1
                        messages.append(LLMMessage(role: .user, content: nudge))
                        continue
                    }

                    let answer = ReasoningText.split(text).answer.trimmingCharacters(in: .whitespacesAndNewlines)

                    return answer.isEmpty
                        ? report(.failed, "The helper didn’t write a report.")
                        : report(.done, answer)
                }

                for call in calls {
                    try Task.checkCancellation()
                    progress.activity = ToolCallSummary(call: call).activeTitle
                    await onProgress(progress)

                    let result = ProjectAgentTools.execute(
                        name: call.name,
                        argumentsJSON: call.argumentsJSON,
                        toolCallID: call.id,
                        context: context,
                        access: .readOnly,
                        maxResultCharacters: resultLimit
                    )

                    let content: String

                    if case .text(let resultText) = result {
                        content = resultText
                    } else {
                        content = "Error: helper agents can only read. Describe the change in your report instead."
                    }

                    messages.append(LLMMessage(role: .tool, content: content, toolCallID: call.id, toolName: call.name))
                }

                progress.activity = "Thinking…"
                await onProgress(progress)
            }
        } catch {
            if error is CancellationError || Task.isCancelled {
                return report(.stopped, "Stopped before it finished.")
            }

            return report(.failed, "Error: \(error.localizedDescription)")
        }
    }
}

/// A helper agent the chat's agent started, for the Tasks panel.
nonisolated struct SubAgentStatus: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let startedAt: Date
    var progress = SubAgentRunner.Progress()
    /// Set once it has reported.
    var report: SubAgents.Report?
}
