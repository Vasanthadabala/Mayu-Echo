import Foundation

/// Prompt-based tool-calling for models with no native function-calling API: the local
/// engines (MLX, llama.cpp), and remote models whose server rejects tool schemas. The
/// available tools and a strict output format are injected into the prompt as plain text,
/// and the model's reply is then parsed for tool calls.
nonisolated enum LocalToolProtocol {
    static let fenceTag = "tool_call"
    /// The tag Qwen, Hermes, and many other models were trained to use. They often fall back
    /// to it whatever the prompt says.
    static let openTag = "<tool_call>"
    private static let closeTag = "</tool_call>"
    private static let fence = "```"

    /// Each tool's one-line description, in the order the model sees them.
    private static let toolDescriptions: [(name: String, description: String)] = [
        ("search_files", #"{"query": "<text>", "is_regex": false, "path": "<optional dir>", "file_extension": "<optional, e.g. swift>"} — greps EVERY file at once. Best way to scan the project."#),
        ("find_files", #"{"name_contains": "<optional substring>", "path": "<optional dir>"} — lists file paths recursively."#),
        ("semantic_search", #"{"query": "<what you're looking for, in plain words>", "limit": <optional>} — finds code by what it does when you don't know the names."#),
        ("read_file", #"{"path": "<file>", "offset": <optional 1-based start line>, "limit": <optional line count>, "char_offset": <optional, for files with very long lines>} — returns lines prefixed with "<number><tab>". Those numbers are display only and are NOT part of the file. Minified JSON gets an outline instead."#),
        ("list_directory", #"{"path": "<dir, empty string for root>"}"#),
        (AgentTodoList.toolName, #"{"summary": "<one sentence: what you'll do overall>", "todos": [{"content": "<step>", "status": "pending|in_progress|completed"}]} — your task list for work with 3+ steps, which the user sees. Always send the full list; the summary only with the first one."#),
        ("str_replace", #"{"path": "<file>", "old_str": "<exact snippet>", "new_str": "<replacement>"} — your PRIMARY edit tool. 'old_str' must match the file byte-for-byte and appear exactly once. NEVER include the line numbers from read_file in it."#),
        ("edit_file", #"{"path": "<file>", "content": "<full new file contents>"} — only for new files or full rewrites."#),
        ("delete_file", #"{"path": "<file>"} — deletes one file by moving it to the Trash. Use it instead of `rm`: the user can undo it."#),
        ("move_file", #"{"from": "<file>", "to": "<new path, with the file name>"} — renames or moves one file. Creates missing folders and never overwrites. Use it instead of `mv`: the user can undo it."#),
        ("run_terminal_command", #"{"command": "<shell command>", "timeout_seconds": <optional>, "run_in_background": <optional, true for servers and watchers>}"#),
        (BackgroundCommandTools.readToolName, #"{"id": "<like bg1>", "all": <optional>} — what a background command printed since you last read it, and whether it's still running."#),
        (BackgroundCommandTools.stopToolName, #"{"id": "<like bg1>"} — stops a background command."#)
    ]

    /// Instructions appended to the system prompt so the model knows which tools exist and
    /// exactly how to call them.
    static func systemInstructions(for access: AgentToolAccess, images: Bool = false, web: Bool = false, agents: Bool = false, external: [ExternalToolSpec] = []) -> String {
        var descriptions = toolDescriptions.filter { ProjectAgentTools.isPermitted($0.name, access: access) }
        descriptions += external.map { ($0.name, $0.textDescription) }

        if agents && access.allowsTools {
            descriptions.append((SubAgents.toolName, SubAgents.textDescription))
        }

        if images {
            descriptions.append((ImageGeneration.toolName, ImageGeneration.textDescription))
        }

        if web {
            descriptions += WebAccess.textDescriptions
        }

        let extras = [images ? "draw pictures" : nil, web ? "search the web" : nil].compactMap(\.self)

        let tools = descriptions
            .map { "- \($0.name): \($0.description)" }
            .joined(separator: "\n")

        let purpose: String
        let example: String
        let investigate: String

        switch access {
        case .full, .readOnly:
            purpose = "You can \(access == .full ? "inspect and edit" : "inspect") the project\(extras.isEmpty ? "" : ", and " + extras.joined(separator: " and ")) by calling tools."
            example = #"{"name": "search_files", "arguments": {"query": "TODO"}}"#
            investigate = "\n- Investigate on your own: to scan/review the project or find bugs, call search_files and read_file yourself rather than asking the user what to look at."
        case .none:
            purpose = "You can \(extras.joined(separator: " and ")) by calling tools."
            example = images
                ? #"{"name": "generate_image", "arguments": {"prompt": "A watercolor fox in a snowy forest at dawn", "aspect_ratio": "16:9"}}"#
                : #"{"name": "web_search", "arguments": {"query": "latest Swift release"}}"#
            investigate = ""
        }

        return """

        # Calling tools
        \(purpose) To call a tool, end your reply with a fenced code block tagged `tool_call` containing a single JSON object, with nothing after it:

        ```tool_call
        \(example)
        ```

        Tools and their arguments:
        \(tools)

        Rules:
        - Put tool_call block(s) at the END of your reply. To call several tools that don't depend on each other, like reading a few files, put one block after another: they all run in one step, which is much faster than one per reply.
        - After calling a tool, stop and wait — the result is sent back to you, then you continue.\(investigate)
        - When you are finished and ready to answer the user, reply normally with NO tool_call block.
        """
    }

    /// Rewrites the conversation so a plain system/user/assistant chat model can follow a
    /// tool exchange: the tool list is added to the system prompt, an assistant message that
    /// carried a tool call is rendered back as its `tool_call` block, and a tool result is
    /// rendered as a user message the model can read.
    static func prepare(_ messages: [LLMMessage], access: AgentToolAccess, images: Bool = false, web: Bool = false, agents: Bool = false, external: [ExternalToolSpec] = []) -> [LLMMessage] {
        let instructions = systemInstructions(for: access, images: images, web: web, agents: agents, external: external)
        var result: [LLMMessage] = []
        var injectedSchema = false

        for message in messages {
            switch message.role {
            case .system:
                if injectedSchema {
                    result.append(message)
                } else {
                    result.append(LLMMessage(role: .system, content: message.content + "\n" + instructions))
                    injectedSchema = true
                }

            case .assistant:
                if let calls = message.toolCalls, !calls.isEmpty {
                    let blocks = calls.map { call in
                        let arguments = call.argumentsJSON.isEmpty ? "{}" : call.argumentsJSON
                        return "\n\n```\(fenceTag)\n{\"name\": \"\(call.name)\", \"arguments\": \(arguments)}\n```"
                    }
                    result.append(LLMMessage(role: .assistant, content: message.content + blocks.joined()))
                } else {
                    result.append(message)
                }

            case .tool:
                let name = message.toolName ?? "tool"
                let content = "Tool result (\(name)):\n\(message.content)"

                // Merge consecutive results: many chat templates require user and assistant
                // messages to alternate.
                if let last = result.last, last.role == .user, last.content.hasPrefix("Tool result (") {
                    result[result.count - 1].content += "\n\n" + content
                } else {
                    result.append(LLMMessage(role: .user, content: content))
                }

            case .user:
                result.append(message)
            }
        }

        if !injectedSchema {
            result.insert(
                LLMMessage(role: .system, content: "You are an agentic coding assistant in the Mayu Echo app.\n" + instructions),
                at: 0
            )
        }

        return result
    }

    // MARK: - Parsing

    /// Whether a code block with this language tag could be a tool call the model labelled
    /// differently.
    static func mayContainToolCall(fenceInfo: String) -> Bool {
        ["", "json", "tool", "tools", "tool_code", "tool_calls", fenceTag].contains(fenceInfo)
    }

    /// Parses tool calls out of a completed response, if any. Returns the calls plus the text
    /// before the first one (the model's explanation), which should be shown to the user.
    ///
    /// Multiple calls are accepted even though the prompt asks for one: models often send
    /// several, and honoring them all is both faster and more forgiving than dropping some.
    static func parseToolCalls(in text: String) -> (calls: [ToolCallRequest], precedingText: String)? {
        var calls: [ToolCallRequest] = []
        var firstCallStart: String.Index?
        var position = text.startIndex

        while position < text.endIndex {
            let fenceRange = text.range(of: fence, range: position..<text.endIndex)
            let tagRange = text.range(of: openTag, range: position..<text.endIndex)

            if let tagRange, fenceRange.map({ tagRange.lowerBound < $0.lowerBound }) ?? true {
                let parsed = parseTaggedCall(in: text, openTag: tagRange)

                if !parsed.calls.isEmpty {
                    calls += parsed.calls
                    firstCallStart = firstCallStart ?? tagRange.lowerBound
                }

                position = parsed.end
            } else if let fenceRange {
                let parsed = parseFencedCall(in: text, openFence: fenceRange)

                if !parsed.calls.isEmpty {
                    calls += parsed.calls
                    firstCallStart = firstCallStart ?? fenceRange.lowerBound
                }

                position = parsed.end
            } else {
                break
            }
        }

        guard !calls.isEmpty, let firstCallStart else {
            return nil
        }

        let preceding = String(text[..<firstCallStart])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return (calls, preceding)
    }

    private static func parseTaggedCall(
        in text: String,
        openTag tagRange: Range<String.Index>
    ) -> (calls: [ToolCallRequest], end: String.Index) {
        // Models often stop before writing the closing tag, so the end of the text counts too.
        let closeRange = text.range(of: closeTag, range: tagRange.upperBound..<text.endIndex)
        let body = text[tagRange.upperBound..<(closeRange?.lowerBound ?? text.endIndex)]

        return (
            toolCalls(fromJSON: String(body), requireKnownTool: false, allowsTextAfter: true),
            closeRange?.upperBound ?? text.endIndex
        )
    }

    private static func parseFencedCall(
        in text: String,
        openFence: Range<String.Index>
    ) -> (calls: [ToolCallRequest], end: String.Index) {
        guard let firstClose = text.range(of: fence, range: openFence.upperBound..<text.endIndex) else {
            // Models often stop just before the closing fence, so treat the end of the text as
            // one. A reply that was cut off isn't complete JSON, so it won't parse as a call.
            let (info, bodyStart) = fenceInfo(in: text, from: openFence.upperBound, limit: text.endIndex)

            guard mayContainToolCall(fenceInfo: info) else {
                return ([], text.endIndex)
            }

            return (
                toolCalls(
                    fromJSON: String(text[bodyStart...]),
                    requireKnownTool: info != fenceTag,
                    allowsTextAfter: info == fenceTag
                ),
                text.endIndex
            )
        }

        let (info, bodyStart) = fenceInfo(in: text, from: openFence.upperBound, limit: firstClose.lowerBound)

        guard mayContainToolCall(fenceInfo: info) else {
            return ([], firstClose.upperBound)
        }

        // Only a block explicitly tagged `tool_call` may name an unknown tool. Otherwise any
        // JSON with a "name" key (like a package.json sample) would look like a call.
        let isExplicit = info == fenceTag

        // The arguments may themselves contain ``` (for example when editing Markdown), so
        // keep extending to later fences until the JSON is complete.
        var close: Range<String.Index>? = firstClose

        while let candidate = close {
            let body = String(text[bodyStart..<candidate.lowerBound])
            let calls = toolCalls(fromJSON: body, requireKnownTool: !isExplicit, allowsTextAfter: isExplicit)

            if !calls.isEmpty {
                return (calls, candidate.upperBound)
            }

            guard isExplicit else {
                break
            }

            close = text.range(of: fence, range: candidate.upperBound..<text.endIndex)
        }

        return ([], firstClose.upperBound)
    }

    /// Splits off a fence's language tag, unless the JSON starts on that same line.
    private static func fenceInfo(
        in text: String,
        from start: String.Index,
        limit: String.Index
    ) -> (info: String, bodyStart: String.Index) {
        let region = text[start..<limit]
        let lineEnd = region.firstIndex(where: \.isNewline) ?? limit
        let firstLine = region[..<lineEnd]

        if let brace = firstLine.firstIndex(of: "{") {
            return (firstLine[..<brace].trimmingCharacters(in: .whitespaces).lowercased(), brace)
        }

        return (firstLine.trimmingCharacters(in: .whitespaces).lowercased(), lineEnd)
    }

    /// The calls in a block: one JSON object, a list of them, or several one after another,
    /// such as one a line. Models often put several calls in one block.
    ///
    /// - Parameter allowsTextAfter: Whether the calls may be followed by other text, for a
    ///   block that says it's a tool call. Small models often carry on writing in the block
    ///   after the call, as if it had already run ("I've created your PDF…"). The calls at
    ///   the start still count, and that text is dropped: the model answers once it has the
    ///   real result.
    private static func toolCalls(
        fromJSON text: String,
        requireKnownTool: Bool,
        allowsTextAfter: Bool = false
    ) -> [ToolCallRequest] {
        let json = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if let value = try? JSONSerialization.jsonObject(with: Data(json.utf8)) {
            let objects = (value as? [Any])?.compactMap { $0 as? [String: Any] } ?? [value as? [String: Any]].compactMap(\.self)
            return objects.compactMap { toolCall(from: $0, requireKnownTool: requireKnownTool) }
        }

        // All of it has to be calls. Otherwise it's something else, like a JSON sample.
        let pieces = topLevelObjects(in: json)

        if pieces.count > 1 {
            let calls = toolCalls(fromObjects: pieces, requireKnownTool: requireKnownTool)

            if !calls.isEmpty {
                return calls
            }
        }

        guard allowsTextAfter else {
            return []
        }

        let (objects, rest) = leadingObjectsAndRest(in: json)

        // An object that's begun but not finished, like a second call whose content has a ```
        // that was taken for the end of the block, means the block goes on past here.
        guard rest.first != "{" else {
            return []
        }

        return toolCalls(fromObjects: objects, requireKnownTool: requireKnownTool)
    }

    /// The calls the objects make, or none unless every one is a call.
    private static func toolCalls(fromObjects objects: [String], requireKnownTool: Bool) -> [ToolCallRequest] {
        let calls = objects.compactMap { object in
            ((try? JSONSerialization.jsonObject(with: Data(object.utf8))) as? [String: Any])
                .flatMap { toolCall(from: $0, requireKnownTool: requireKnownTool) }
        }

        return calls.count == objects.count ? calls : []
    }

    /// The `{…}` objects the text starts with, one after another, up to the first thing that
    /// isn't one. Commas and white space between them are skipped.
    static func leadingObjects(in text: String) -> [String] {
        leadingObjectsAndRest(in: text).objects
    }

    /// The leading objects, and the text after them. Read once, start to end.
    private static func leadingObjectsAndRest(in text: String) -> (objects: [String], rest: Substring) {
        var objects: [String] = []
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))

        while rest.first == "{", let end = endOfObject(startingAt: rest) {
            objects.append(String(rest[...end]))
            rest = rest[rest.index(after: end)...].drop { $0.isWhitespace || $0 == "," }
        }

        return (objects, rest)
    }

    /// Where the object the text starts with ends, matching braces outside strings. Nil if it
    /// isn't finished.
    private static func endOfObject(startingAt text: Substring) -> Substring.Index? {
        var depth = 0
        var isInString = false
        var isEscaped = false

        for index in text.indices {
            let character = text[index]

            if isInString {
                if isEscaped {
                    isEscaped = false
                } else if character == "\\" {
                    isEscaped = true
                } else if character == "\"" {
                    isInString = false
                }

                continue
            }

            switch character {
            case "\"" where depth > 0:
                isInString = true
            case "{":
                depth += 1
            case "}" where depth > 0:
                depth -= 1

                if depth == 0 {
                    return index
                }
            default:
                break
            }
        }

        return nil
    }

    /// The `{…}` objects written one after another, found by matching braces outside strings.
    /// Text between them, like commas or new lines, is skipped.
    static func topLevelObjects(in text: String) -> [String] {
        var objects: [String] = []
        var depth = 0
        var isInString = false
        var isEscaped = false
        var start: String.Index?

        for index in text.indices {
            let character = text[index]

            if isInString {
                if isEscaped {
                    isEscaped = false
                } else if character == "\\" {
                    isEscaped = true
                } else if character == "\"" {
                    isInString = false
                }

                continue
            }

            switch character {
            case "\"" where depth > 0:
                isInString = true
            case "{":
                if depth == 0 {
                    start = index
                }
                depth += 1
            case "}" where depth > 0:
                depth -= 1
                if depth == 0, let begin = start {
                    objects.append(String(text[begin...index]))
                    start = nil
                }
            default:
                break
            }
        }

        return objects
    }

    /// Whether a block that isn't tagged `tool_call` may call this, so a JSON sample that
    /// happens to have a "name" isn't taken for a call.
    static func isOfferedTool(_ name: String) -> Bool {
        ProjectAgentTools.isKnownTool(name) || name == ImageGeneration.toolName
            || WebAccess.toolNames.contains(name) || name == SubAgents.toolName
            || ExternalToolSpec.isExternal(name) || name == UserQuestions.toolName
            || name == DocumentTools.toolName
    }

    private static let argumentKeys = ["arguments", "parameters", "input", "args", "action_input"]

    private static func toolCall(from object: [String: Any], requireKnownTool: Bool) -> ToolCallRequest? {
        // OpenAI's shape, which models trained on it often write as text:
        // {"type": "function", "function": {"name": …, "arguments": …}}
        if let function = object["function"] as? [String: Any], function["name"] is String {
            return toolCall(from: function, requireKnownTool: requireKnownTool)
        }

        let nameKeys = ["name", "tool", "function", "action"]

        guard let name = firstValue(in: object, keys: nameKeys) as? String,
              !requireKnownTool || isOfferedTool(name) else {
            return nil
        }

        var argumentsJSON = "{}"
        var arguments = firstValue(in: object, keys: argumentKeys)

        // Some models put the arguments beside the name: {"name": "read_file", "path": "a.swift"}.
        // Only for a tool that's really offered, so an unrelated JSON sample isn't read as one.
        if arguments == nil, isOfferedTool(name) {
            let rest = object.filter { !nameKeys.contains($0.key) && $0.key != "type" && $0.key != "id" }

            if !rest.isEmpty {
                arguments = rest
            }
        }

        if let dictionary = arguments as? [String: Any],
           let data = try? JSONSerialization.data(withJSONObject: dictionary),
           let string = String(data: data, encoding: .utf8) {
            argumentsJSON = string
        } else if let string = arguments as? String {
            argumentsJSON = string
        }

        return ToolCallRequest(id: UUID().uuidString, name: name, argumentsJSON: argumentsJSON)
    }

    private static func firstValue(in object: [String: Any], keys: [String]) -> Any? {
        keys.lazy.compactMap { object[$0] }.first
    }
}
