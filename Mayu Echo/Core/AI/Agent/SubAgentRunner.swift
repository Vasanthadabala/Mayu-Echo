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

    /// Times a helper that stops short is asked to carry on (see `UnfinishedReply`).
    private static let maximumNudges = 2

    /// - Parameter checkpoint: Where this helper was cut short last time, to carry on from.
    func run(
        _ assignment: SubAgents.Assignment,
        resuming checkpoint: SubAgents.Checkpoint? = nil,
        onProgress: @escaping @Sendable (Progress) async -> Void
    ) async -> SubAgents.Outcome {
        let start = Date()
        let engine = RemoteAPIEngine()
        var budget = ConversationHistory.inputBudget(
            contextLength: model.workingContextLength,
            maxResponseTokens: options.maxTokens
        )
        var messages = checkpoint?.messages ?? [
            LLMMessage(role: .system, content: SubAgents.systemPrompt(projectRoot: context.rootPath)),
            LLMMessage(role: .user, content: assignment.task)
        ]
        var progress = Progress()
        progress.steps = checkpoint?.steps ?? 0
        progress.activity = checkpoint == nil ? progress.activity : "Carrying on…"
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

        /// What it has to carry on from, if it got anywhere.
        func checkpointNow() -> SubAgents.Checkpoint? {
            let kept = SubAgents.resumable(messages)
            return kept.count > 2 ? SubAgents.Checkpoint(messages: kept, steps: progress.steps) : nil
        }

        await onProgress(progress)

        do {
            while true {
                try Task.checkCancellation()

                // Out of steps, it's asked for its report.
                let isLastStep = progress.steps >= SubAgents.maximumSteps

                if isLastStep {
                    messages.append(LLMMessage(role: .user, content: SubAgents.reportNow))
                }

                var text = ""
                var calls: [ToolCallRequest] = []
                var providerReply: ProviderReply?
                var retries = 0
                var overflowRetries = 0
                /// How long nothing has got through in this step.
                var stalled: TimeInterval = 0

                while true {
                    let attemptStart = Date()
                    var lastEvent: Date?

                    do {
                        text = ""
                        calls = []
                        providerReply = nil

                        let stream = await engine.streamChat(
                            // Everything after the task is one turn, nudges included.
                            messages: ConversationHistory.fitted(messages, tokenBudget: budget, currentTurnStart: 1),
                            model: model,
                            options: options,
                            // The tools stay on offer for the report too. Some providers turn
                            // down a request that has earlier tool calls but offers no tools.
                            // A call made now is ignored below.
                            toolAccess: .readOnly
                        )

                        for try await event in stream {
                            lastEvent = Date()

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
                            case .usage, .toolCallProgress, .reachedTokenLimit, .thinkingReachedLimit, .completed:
                                break
                            }
                        }

                        break
                    } catch LLMEngineError.contextOverflow where overflowRetries < 2 {
                        // Estimated to fit, but the server counted more: send less.
                        overflowRetries += 1
                        budget = budget * 7 / 10
                    } catch where NetworkRetry.isTransient(error) {
                        // A failure that might pass doesn't fail the helper: this step is
                        // tried again for a few minutes.
                        retries += 1

                        if lastEvent == nil {
                            stalled += Date().timeIntervalSince(attemptStart)
                        }

                        // Still nothing: it stops here and keeps what it read.
                        if let failure = NetworkRetry.failure(for: error, stalledFor: stalled, isOnline: NetworkWatcher.shared.isOnline, attempts: retries) {
                            throw failure
                        }

                        NetworkLog.dropped(
                            error,
                            in: "helper agent “\(assignment.title)”",
                            attempt: retries,
                            after: Date().timeIntervalSince(attemptStart),
                            silence: lastEvent.map { Date().timeIntervalSince($0) }
                        )

                        // Without internet, it waits for it to come back, for what's left of
                        // the time.
                        if !NetworkWatcher.shared.isOnline {
                            progress.activity = "No internet connection. Waiting for it to come back…"
                            await onProgress(progress)
                            let waitStart = Date()
                            let isBack = try await NetworkWatcher.shared.waitUntilOnline(timeout: NetworkRetry.patience - stalled)
                            stalled += Date().timeIntervalSince(waitStart)

                            guard isBack else {
                                throw NetworkRetry.failure(for: error, stalledFor: NetworkRetry.patience, isOnline: false) ?? error
                            }

                            retries = 0
                            progress.activity = "Back online. Trying again…"
                            await onProgress(progress)
                            continue
                        }

                        let delay = NetworkRetry.delay(beforeRetry: retries)
                        progress.activity = "\(NetworkRetry.reason(for: error, isOnline: true)) Trying again in \(Int(delay))s (attempt \(retries + 1))…"
                        await onProgress(progress)
                        try await Task.sleep(for: .seconds(delay))
                        stalled += delay
                        progress.activity = "Trying again (attempt \(retries + 1))…"
                        await onProgress(progress)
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

                    return SubAgents.Outcome(report: answer.isEmpty
                        ? report(.failed, "The helper didn’t write a report.")
                        : report(.done, answer))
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
            // Cut short, not failed for good: what it read is kept, so it can carry on.
            if error is CancellationError || Task.isCancelled {
                return SubAgents.Outcome(report: report(.stopped, "Stopped before it finished."), checkpoint: checkpointNow())
            }

            if case LLMEngineError.stalled(let reason) = error {
                return SubAgents.Outcome(
                    report: report(.failed, "Cut short. \(reason)"),
                    checkpoint: checkpointNow(),
                    stalled: reason
                )
            }

            return SubAgents.Outcome(report: report(.failed, "Error: \(error.localizedDescription)"), checkpoint: checkpointNow())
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
