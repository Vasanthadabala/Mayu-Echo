import Foundation

/// One thing the agent did, and how it turned out.
nonisolated struct ActivityStep: Identifiable, Equatable, Sendable {
    let call: ToolCallRequest
    /// Nil until the step finishes.
    let result: LLMMessage?

    var id: String { call.id }

    /// Whether this step changed a file: an edit, a delete, or a move.
    var isEdit: Bool {
        result?.diffPath != nil
    }

    /// Always worth seeing, even when the other steps are hidden: file changes, and anything
    /// that didn't go as planned.
    var isImportant: Bool {
        isEdit || result.map { ToolActivityStatus(message: $0) != .succeeded } ?? true
    }
}

/// Steps the agent took one after another, without saying anything in between.
nonisolated struct ActivityGroup: Identifiable, Equatable, Sendable {
    let id: String
    var steps: [ActivityStep]

    /// For example, "Read 3 files, searched twice, ran 1 command".
    var summary: String {
        var reads = Set<String>()
        var readCalls = 0
        var searches = 0
        var edited = Set<String>()
        var deleted = 0
        var moved = 0
        var commands = 0
        var pictures = 0
        var webSearches = 0
        var pages = 0
        var helpers = 0
        var others = 0

        for step in steps {
            switch step.call.name {
            case "read_file":
                readCalls += 1
                if let path = Self.path(of: step.call) {
                    reads.insert(path)
                }
            case "search_files", "find_files", "list_directory", "semantic_search":
                searches += 1
            case "edit_file", "str_replace":
                if step.isEdit {
                    edited.insert(Self.path(of: step.call) ?? step.id)
                } else {
                    others += 1
                }
            case "delete_file" where step.isEdit:
                deleted += 1
            case "move_file" where step.isEdit:
                moved += 1
            case "run_terminal_command":
                commands += 1
            case ImageGeneration.toolName:
                pictures += 1
            case WebAccess.searchToolName:
                webSearches += 1
            case WebAccess.fetchToolName:
                pages += 1
            case SubAgents.toolName:
                helpers += max(1, SubAgents.count(argumentsJSON: step.call.argumentsJSON))
            case AgentTodoList.toolName:
                // The task list is already on screen.
                break
            default:
                others += 1
            }
        }

        func count(_ number: Int, _ noun: String) -> String {
            "\(number) \(noun)\(number == 1 ? "" : "s")"
        }

        var parts: [String] = []

        if readCalls > 0 {
            parts.append("read \(count(max(reads.count, 1), "file"))")
        }

        switch searches {
        case 0: break
        case 1: parts.append("searched once")
        case 2: parts.append("searched twice")
        default: parts.append("searched \(searches) times")
        }

        if !edited.isEmpty {
            parts.append("edited \(count(edited.count, "file"))")
        }

        if deleted > 0 {
            parts.append("deleted \(count(deleted, "file"))")
        }

        if moved > 0 {
            parts.append("moved \(count(moved, "file"))")
        }

        if commands > 0 {
            parts.append("ran \(count(commands, "command"))")
        }

        if pictures > 0 {
            parts.append("drew \(count(pictures, "picture"))")
        }

        switch webSearches {
        case 0: break
        case 1: parts.append("searched the web")
        default: parts.append("searched the web \(webSearches) times")
        }

        if pages > 0 {
            parts.append("opened \(count(pages, "page"))")
        }

        if helpers > 0 {
            parts.append("ran \(count(helpers, "helper agent"))")
        }

        if others > 0 || parts.isEmpty {
            parts.append("took \(count(parts.isEmpty ? steps.count : others, parts.isEmpty ? "step" : "other step"))")
        }

        let text = parts.joined(separator: ", ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    private static func path(of call: ToolCallRequest) -> String? {
        let arguments = (try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8))) as? [String: Any]
        return arguments?["path"] as? String
    }
}

/// What a group of steps shows.
///
/// A long group becomes a one-line summary and stays that way, even while the agent adds to
/// it. Changing back and forth between steps would make the conversation flicker.
nonisolated struct ActivityLayout: Equatable, Sendable {
    /// What the agent is doing now. It's always the same row, so it changes in place.
    enum Current: Equatable, Sendable {
        case step(ActivityStep)
        case thinking
    }

    static let collapseThreshold = 4

    /// Whether there's a summary that shows or hides the steps.
    let hasSummary: Bool
    let steps: [ActivityStep]
    let current: Current?

    /// - Parameters:
    ///   - isActive: Whether the agent is still adding to the group.
    ///   - pendingApprovalIDs: Steps that aren't listed, because they have their own cards.
    init(group: ActivityGroup, isActive: Bool, isExpanded: Bool, pendingApprovalIDs: Set<String>) {
        let unfinished = isActive ? group.steps.first { $0.result == nil } : nil
        let showsEveryStep = group.steps.count <= Self.collapseThreshold || isExpanded

        hasSummary = group.steps.count > Self.collapseThreshold
        steps = group.steps.filter { step in
            guard !pendingApprovalIDs.contains(step.id) else {
                return false
            }

            // Steps that haven't finished take turns in the current row.
            return showsEveryStep || (step.isImportant && !(isActive && step.result == nil))
        }

        if !isActive {
            current = nil
        } else if let unfinished {
            let isShown = showsEveryStep || pendingApprovalIDs.contains(unfinished.id)
            current = isShown ? nil : .step(unfinished)
        } else {
            current = .thinking
        }
    }
}

/// What the conversation shows, in order.
nonisolated enum TranscriptItem: Identifiable, Equatable, Sendable {
    case message(LLMMessage)
    case activity(ActivityGroup)
    /// The result of a command the user ran with /terminal.
    case terminal(LLMMessage)
    /// What the agent made to show: pictures a `generate_image` call drew, with what it was
    /// asked to draw, or a document from `create_document`. They show instead of their step.
    case images(LLMMessage, prompt: String?)

    var id: String {
        switch self {
        case .message(let message), .terminal(let message): return message.id.uuidString
        case .activity(let group): return group.id
        case .images(let message, _): return "images-\(message.id.uuidString)"
        }
    }
}

nonisolated enum TranscriptBuilder {
    /// Turns messages into what the conversation shows.
    ///
    /// Each tool result joins the call that asked for it, and steps in a row become one group
    /// even when they came from separate replies.
    ///
    /// An empty reply is only shown while it's being written, and not after a group of steps.
    /// The group shows that the agent is thinking instead. Otherwise the group would stop and
    /// start being the last item between every step, and change its layout each time.
    ///
    /// - Parameter isGenerating: Whether the last reply is still being written.
    static func items(from messages: [LLMMessage], isGenerating: Bool) -> [TranscriptItem] {
        let results = Dictionary(
            messages.filter { $0.role == .tool }.compactMap { message in
                message.toolCallID.map { ($0, message) }
            },
            uniquingKeysWith: { first, _ in first }
        )
        var items: [TranscriptItem] = []

        for message in messages {
            switch message.role {
            case .user, .system:
                items.append(.message(message))

            case .tool:
                // Other results are shown with their calls.
                if message.toolCallID == nil {
                    items.append(.terminal(message))
                }

            case .assistant:
                let calls = message.toolCalls ?? []
                // Thinking isn't shown, so a reply with nothing else counts as empty.
                let isEmpty = !ReasoningText.hasAnswer(message.content)
                let isBeingWritten = isGenerating && message.id == messages.last?.id
                let followsSteps: Bool

                if case .activity? = items.last {
                    followsSteps = true
                } else {
                    followsSteps = false
                }

                if !isEmpty || (calls.isEmpty && isBeingWritten && !followsSteps) {
                    items.append(.message(message))
                }

                guard !calls.isEmpty else {
                    continue
                }

                let steps = calls.map { ActivityStep(call: $0, result: results[$0.id]) }
                // A picture that's been drawn, or a document that's been made, shows instead of
                // its step. One still being made, or that couldn't be, stays a step.
                let drawn = steps.filter(isMadeOutput)
                let listed = steps.filter { !isMadeOutput($0) }

                if !listed.isEmpty {
                    if case .activity(var group)? = items.last {
                        // Taken out first, so the steps are added to in place. With a copy still
                        // in the list, every step copied all the ones before it.
                        items.removeLast()
                        group.steps += listed
                        items.append(.activity(group))
                    } else {
                        items.append(.activity(ActivityGroup(id: "activity-\(message.id.uuidString)", steps: listed)))
                    }
                }

                // Under the steps that drew them, like a reply.
                for step in drawn {
                    if let result = step.result {
                        let prompt = step.call.name == ImageGeneration.toolName ? picturePrompt(of: step.call) : nil
                        items.append(.images(result, prompt: prompt))
                    }
                }
            }
        }

        return items
    }
}

nonisolated extension TranscriptBuilder {
    /// A `generate_image` step that has its pictures, or a `create_document` step that has
    /// its document.
    static func isMadeOutput(_ step: ActivityStep) -> Bool {
        switch step.call.name {
        case ImageGeneration.toolName:
            return step.result?.attachments?.contains { $0.kind == .image } == true
        case DocumentTools.toolName:
            return step.result?.attachments?.contains { $0.kind == .document } == true
        default:
            return false
        }
    }

    /// What a picture was asked to be, or nil if the call doesn't say.
    static func picturePrompt(of call: ToolCallRequest) -> String? {
        let arguments = (try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8))) as? [String: Any]
        let prompt = (arguments?["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return prompt?.isEmpty == false ? prompt : nil
    }
}

/// A terminal result saved as text, split back into its parts.
nonisolated struct TerminalOutput: Equatable, Sendable {
    let headline: String
    let command: String
    let output: String

    /// Returns nil if the text isn't in the format the app saves.
    init?(content: String) {
        let blocks = MarkdownParser.parse(content)
        let code = blocks.compactMap { block -> String? in
            if case .code(_, let text, _) = block {
                return text
            }

            return nil
        }

        guard code.count == 2, case .paragraph(let headline)? = blocks.first else {
            return nil
        }

        self.headline = headline
        self.command = code[0].hasPrefix("$ ") ? String(code[0].dropFirst(2)) : code[0]
        self.output = code[1]
    }
}
