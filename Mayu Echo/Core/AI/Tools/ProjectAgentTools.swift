import Foundation

/// Where a tool call executes: the active project's root path plus its
/// security-scoped bookmark (needed for folders under Desktop/Documents/Downloads,
/// which macOS's TCC privacy system protects even for non-sandboxed apps).
nonisolated struct ProjectAgentContext: Sendable {
    let rootPath: String
    let bookmarkData: Data?
}

nonisolated enum ToolExecutionResult: Sendable {
    case text(String)
    case pendingEdit(ProjectFileEditProposal)
    case pendingMove(ProjectFileMoveProposal)
    case pendingCommand(ProjectCommandProposal)
}

/// One exact snippet swapped for another, as requested by `str_replace`.
nonisolated struct TextReplacement: Sendable, Hashable {
    let oldText: String
    let newText: String
}

/// A model-proposed file write, held for user approval before anything touches disk.
nonisolated struct ProjectFileEditProposal: Sendable, Identifiable, Hashable {
    let id: UUID
    /// Absolute, safety-checked path.
    let path: String
    let originalContent: String?
    let proposedContent: String
    let toolCallID: String
    /// Set for `str_replace`. `proposedContent` is a copy of the whole file from when the
    /// edit was proposed, so if the file changes before it's approved (often because another
    /// edit to the same file was approved first), this is re-applied to the current content
    /// instead of overwriting it with the old copy.
    var replacement: TextReplacement? = nil
}

/// A model-proposed delete or move of one file, held for approval like an edit. Deleting is
/// moving to the Trash.
nonisolated struct ProjectFileMoveProposal: Sendable, Identifiable, Hashable {
    let id: UUID
    /// Absolute, safety-checked path of the file.
    let path: String
    /// Where the file goes, also absolute and safety-checked. Nil for the Trash.
    let destination: String?
    /// The file's text when this was proposed. If it has changed by the time this is
    /// approved, nothing happens. It's also what a checkpoint writes back after a delete.
    let content: String
    let toolCallID: String
}

/// What an approved edit, delete, or move actually changed. This can differ from the proposal
/// if the file changed while it was waiting for approval.
nonisolated struct AppliedFileEdit: Sendable, Hashable {
    /// Where the file is now, or where it was if it was deleted.
    let path: String
    let originalContent: String?
    /// Nil if the file was deleted.
    let newContent: String?
    /// Where the file was, if it was moved.
    var movedFrom: String? = nil
}

/// A model-proposed shell command, held for user approval before it runs (when the
/// "confirm terminal commands" setting requires it).
nonisolated struct ProjectCommandProposal: Sendable, Identifiable, Hashable {
    let id: UUID
    let command: String
    let toolCallID: String
    var timeout: TimeInterval = TerminalCommandRunner.defaultTimeout
    /// Why this command was flagged as risky, shown on its approval card.
    var riskReason: String? = nil
    /// Left running, like a dev server: the agent carries on, and reads its output later.
    var runsInBackground = false
}

/// Reading and stopping commands left running in the background. The chat keeps them, so
/// these are answered there, not by `ProjectAgentTools.execute`.
nonisolated enum BackgroundCommandTools {
    static let readToolName = "read_background_output"
    static let stopToolName = "stop_background_command"

    static let readSchema: [String: Any] = [
        "name": readToolName,
        "description": "Read what a command started with run_in_background has printed since you last read it, and whether it's still running.",
        "parameters": [
            "type": "object",
            "properties": [
                "id": ["type": "string", "description": "The ID it was given when it started, like \"bg1\"."],
                "all": ["type": "boolean", "description": "True to read all the output that's kept, not just what's new."]
            ],
            "required": ["id"]
        ]
    ]

    static let stopSchema: [String: Any] = [
        "name": stopToolName,
        "description": "Stop a command started with run_in_background, and everything it started.",
        "parameters": [
            "type": "object",
            "properties": [
                "id": ["type": "string", "description": "The ID it was given when it started, like \"bg1\"."]
            ],
            "required": ["id"]
        ]
    ]

    static func id(in argumentsJSON: String) -> String? {
        let object = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any]
        return (object?["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func readsAll(_ argumentsJSON: String) -> Bool {
        let object = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any]
        return object?["all"] as? Bool ?? false
    }
}

nonisolated enum ProjectAgentTools {
    // MARK: - Result budgets

    /// Hard ceiling on any single tool result fed back to the model. Tool output goes
    /// straight into the conversation, so an unbounded result (a big file, a huge grep)
    /// would blow the context window and break the whole agentic loop.
    static let maxToolResultCharacters = 24_000

    /// Default number of lines `read_file` returns when the model doesn't ask for a range.
    static let defaultReadLineLimit = 1_200

    /// The largest file the tools read or edit. Reads stop here, so a huge file (like a
    /// multi-gigabyte model) is never loaded just to be rejected.
    private static let maxReadableFileBytes = 8_000_000
    /// Reading never loads a file into a reply whole, so it can open bigger ones, like a
    /// bundled data catalog.
    private static let maxReadOnlyFileBytes = 64_000_000

    // MARK: - Schemas

    private static let readFileSchema: [String: Any] = [
        "name": "read_file",
        "description": "Read a file's text with line numbers. Path is relative to the project root. Large files are truncated, so use 'offset' and 'limit' to page through a big file (the result tells you the total line count and how to read the rest). Line numbers shown are 1-based and are NOT part of the file — never include them in str_replace arguments. To read several files, call read_file once for each in the same reply: they all run in one step. A file with very long lines, like minified JSON, can't be paged by lines: for JSON you get an outline (its shape, keys, duplicates, and first entries), and 'char_offset' with 'char_count' reads the raw text by character position.",
        "parameters": [
            "type": "object",
            "properties": [
                "path": ["type": "string", "description": "File path relative to the project root, e.g. Sources/App.swift"],
                "offset": ["type": "integer", "description": "Optional 1-based line number to start reading from. Defaults to 1."],
                "limit": ["type": "integer", "description": "Optional maximum number of lines to return. Defaults to \(defaultReadLineLimit)."],
                "char_offset": ["type": "integer", "description": "Optional 0-based character position to read from, for files with very long lines. search_files shows the position of matches in such files."],
                "char_count": ["type": "integer", "description": "Optional number of characters to read with char_offset. Defaults to \(LargeFileReading.defaultCharacterCount)."]
            ],
            "required": ["path"]
        ]
    ]

    private static let listDirectorySchema: [String: Any] = [
        "name": "list_directory",
        "description": "List files and folders inside a directory in the current project. Path is relative to the project root; use an empty string for the root.",
        "parameters": [
            "type": "object",
            "properties": [
                "path": ["type": "string", "description": "Directory path relative to the project root. Empty string means the root."]
            ],
            "required": ["path"]
        ]
    ]

    private static let strReplaceSchema: [String: Any] = [
        "name": "str_replace",
        "description": "Make a targeted edit to an existing file by replacing one exact snippet of text with new text. PREFER THIS over edit_file for any small or localized change — it changes only the matched lines instead of rewriting the whole file. 'old_str' must match the file EXACTLY, including all whitespace and indentation, and must be unique in the file (include a few surrounding lines for context if needed to make it unique).",
        "parameters": [
            "type": "object",
            "properties": [
                "path": ["type": "string", "description": "File path relative to the project root."],
                "old_str": ["type": "string", "description": "The exact existing text to replace, including surrounding whitespace/indentation. Must appear exactly once in the file."],
                "new_str": ["type": "string", "description": "The replacement text. Use an empty string to delete the matched text."]
            ],
            "required": ["path", "old_str", "new_str"]
        ]
    ]

    private static let editFileSchema: [String: Any] = [
        "name": "edit_file",
        "description": "Replace the ENTIRE contents of a file. Use this only to create a new file or when rewriting most of a file. For small or localized changes, use str_replace instead so you don't regenerate the whole file. The user must approve before anything is written to disk. Path is relative to the project root; if the file does not exist it will be created.",
        "parameters": [
            "type": "object",
            "properties": [
                "path": ["type": "string", "description": "File path relative to the project root."],
                "content": ["type": "string", "description": "The complete new contents of the file."]
            ],
            "required": ["path", "content"]
        ]
    ]

    private static let deleteFileSchema: [String: Any] = [
        "name": "delete_file",
        "description": "Delete one file by moving it to the Trash. ALWAYS use this instead of 'rm' in a terminal command: the user can undo it, and it works when terminal commands are turned off. It deletes one text file at a time, not folders. The user may have to approve it first. Path is relative to the project root.",
        "parameters": [
            "type": "object",
            "properties": [
                "path": ["type": "string", "description": "Path of the file to delete, relative to the project root."]
            ],
            "required": ["path"]
        ]
    ]

    private static let moveFileSchema: [String: Any] = [
        "name": "move_file",
        "description": "Rename a file, or move it to another folder in the project. ALWAYS use this instead of 'mv' in a terminal command: the user can undo it, and it works when terminal commands are turned off. Folders in 'to' that don't exist yet are created. It never overwrites: if a file already exists at 'to', nothing is moved. It moves one text file at a time, not folders. The file's contents don't change, so update whatever refers to its old path afterwards. The user may have to approve it first.",
        "parameters": [
            "type": "object",
            "properties": [
                "from": ["type": "string", "description": "Current path of the file, relative to the project root."],
                "to": ["type": "string", "description": "New path of the file, including its file name, relative to the project root, e.g. Sources/Models/User.swift"]
            ],
            "required": ["from", "to"]
        ]
    ]

    private static let semanticSearchSchema: [String: Any] = [
        "name": "semantic_search",
        "description": "Find code by what it does, when you don't know the names to search for, like \"where API keys are stored\" or \"how a chat is saved\". It ranks sections of files by meaning and by words, and returns the best with their line numbers. Use search_files instead for exact text or names. The first search in a project takes a moment while it's indexed.",
        "parameters": [
            "type": "object",
            "properties": [
                "query": ["type": "string", "description": "What you're looking for, in plain words."],
                "limit": ["type": "integer", "description": "How many sections to return. Defaults to 8, at most 20."]
            ],
            "required": ["query"]
        ]
    ]

    private static let searchFilesSchema: [String: Any] = [
        "name": "search_files",
        "description": "Search the text of every file in the project for a pattern and return matching lines with their file path and line number — like grep. Use this to locate code across the WHOLE project (find a symbol, a string, a TODO, an anti-pattern, etc.) instead of opening files one by one. This is the fastest way to scan the project.",
        "parameters": [
            "type": "object",
            "properties": [
                "query": ["type": "string", "description": "Text or regular expression to search for."],
                "is_regex": ["type": "boolean", "description": "Set true to treat 'query' as a regular expression. Defaults to false (plain substring, case-insensitive)."],
                "path": ["type": "string", "description": "Optional subdirectory (relative to the project root) to limit the search to. Empty or omitted searches the whole project."],
                "file_extension": ["type": "string", "description": "Optional file extension filter, e.g. 'swift' to only search .swift files."]
            ],
            "required": ["query"]
        ]
    ]

    private static let findFilesSchema: [String: Any] = [
        "name": "find_files",
        "description": "List the paths of files in the project recursively, optionally filtered by name. Use this to get an overview of the project structure or to find all files of a kind (e.g. every .swift file) before reading or searching them.",
        "parameters": [
            "type": "object",
            "properties": [
                "name_contains": ["type": "string", "description": "Optional substring the file name must contain (case-insensitive), e.g. 'View' or '.swift'."],
                "path": ["type": "string", "description": "Optional subdirectory (relative to the project root) to list within. Empty or omitted lists the whole project."]
            ],
            "required": []
        ]
    ]

    private static let runCommandSchema: [String: Any] = [
        "name": "run_terminal_command",
        "description": "Run a shell command in the current project's root directory. Depending on the user's settings, this may require their approval before it runs.",
        "parameters": [
            "type": "object",
            "properties": [
                "command": ["type": "string", "description": "The shell command to run, e.g. 'swift build' or 'ls -la'. It cannot answer prompts, so pass flags like --yes where needed."],
                "timeout_seconds": ["type": "integer", "description": "Optional time limit. Defaults to \(Int(TerminalCommandRunner.defaultTimeout)), maximum \(Int(TerminalCommandRunner.maximumTimeout)). Raise it for slow builds or test suites."],
                "run_in_background": ["type": "boolean", "description": "True for something that keeps running, like a dev server or a watcher. It starts, you get an ID like \"bg1\" back at once, and you carry on. Read its output with \(BackgroundCommandTools.readToolName) and stop it with \(BackgroundCommandTools.stopToolName). Never start one without it."]
            ],
            "required": ["command"]
        ]
    ]

    private static let updateTodosSchema: [String: Any] = [
        "name": AgentTodoList.toolName,
        "description": "Create or update your task list, which the user sees live in the conversation. Use it for work with three or more steps, before you start. Send the COMPLETE list every time, because it replaces the previous one. Keep exactly one item in_progress while you work, and mark each item completed as soon as it is done, before starting the next. Skip it for simple requests.",
        "parameters": [
            "type": "object",
            "properties": [
                "summary": [
                    "type": "string",
                    "description": "One sentence, in the first person, saying what you'll do overall, shown above the list. For example: \"I'll map the codebase, scan it for bugs in parallel, verify the findings, and write up a report.\" Send it with the first list. Later updates can leave it out."
                ],
                "todos": [
                    "type": "array",
                    "description": "The full task list, in order.",
                    "items": [
                        "type": "object",
                        "properties": [
                            "content": ["type": "string", "description": "A short step in plain words, starting with a verb, such as \"Verify the most serious findings\"."],
                            "status": ["type": "string", "enum": ["pending", "in_progress", "completed"]]
                        ],
                        "required": ["content", "status"]
                    ]
                ]
            ],
            "required": ["todos"]
        ]
    ]

    private static let allSchemas: [[String: Any]] = [
        readFileSchema,
        listDirectorySchema,
        findFilesSchema,
        searchFilesSchema,
        semanticSearchSchema,
        updateTodosSchema,
        strReplaceSchema,
        editFileSchema,
        deleteFileSchema,
        moveFileSchema,
        runCommandSchema,
        BackgroundCommandTools.readSchema,
        BackgroundCommandTools.stopSchema
    ]

    /// Tools that can't change anything. Everything else needs `.full` access, so a tool
    /// added later is off-limits to Ask and Plan until it's deliberately listed here.
    private static let readOnlyToolNames: Set<String> = [
        "read_file", "list_directory", "find_files", "search_files", "semantic_search", AgentTodoList.toolName
    ]

    private static let allToolNames = Set(allSchemas.compactMap { $0["name"] as? String })

    static func isKnownTool(_ name: String) -> Bool {
        allToolNames.contains(name)
    }

    static func isPermitted(_ name: String, access: AgentToolAccess) -> Bool {
        switch access {
        case .none: return false
        case .readOnly: return readOnlyToolNames.contains(name)
        case .full: return isKnownTool(name)
        }
    }

    /// The project's tools for this access, and drawing pictures if it's offered. Drawing
    /// doesn't touch the project, so it's offered in every mode, and in chats without one.
    ///
    /// - Parameter external: Tools from the user's MCP servers, already chosen for the mode.
    private static func schemas(for access: AgentToolAccess, images: Bool, web: Bool, agents: Bool, external: [ExternalToolSpec]) -> [[String: Any]] {
        allSchemas.filter { schema in
            (schema["name"] as? String).map { isPermitted($0, access: access) } ?? false
        } + (images ? [ImageGeneration.schema] : []) + (web ? WebAccess.schemas : [])
            // Helpers only read the project, so any mode with tools can use them.
            + (agents && access.allowsTools ? [SubAgents.schema] : [])
            + external.map(\.schema)
    }

    /// OpenAI-style function-calling schema (`{"type": "function", "function": {... "parameters": ...}}`).
    static func toolSchemas(for access: AgentToolAccess, images: Bool = false, web: Bool = false, agents: Bool = false, external: [ExternalToolSpec] = []) -> [[String: Any]] {
        schemas(for: access, images: images, web: web, agents: agents, external: external).map { schema in
            ["type": "function", "function": schema]
        }
    }

    /// Tool schema for OpenAI's Responses API (flat, with the type alongside the name).
    ///
    /// Strict mode has to be turned off. Otherwise, the API uses it when it can, which makes
    /// every optional argument required.
    static func responsesToolSchemas(for access: AgentToolAccess, images: Bool = false, web: Bool = false, agents: Bool = false, external: [ExternalToolSpec] = []) -> [[String: Any]] {
        schemas(for: access, images: images, web: web, agents: agents, external: external).map { schema in
            schema.merging(["type": "function", "strict": false]) { _, new in new }
        }
    }

    /// Anthropic-style tool schema (flat, `input_schema` instead of `parameters`).
    static func anthropicToolSchemas(for access: AgentToolAccess, images: Bool = false, web: Bool = false, agents: Bool = false, external: [ExternalToolSpec] = []) -> [[String: Any]] {
        schemas(for: access, images: images, web: web, agents: agents, external: external).map { schema in
            var converted = schema
            converted["input_schema"] = schema["parameters"]
            converted.removeValue(forKey: "parameters")
            return converted
        }
    }

    // MARK: - Execution

    /// - Parameter maxResultCharacters: Ceiling for this call's text result. Callers scale
    ///   it to the active model's context window — a result that fits a 200K-token API model
    ///   would swamp an 8K-token local one.
    static func execute(
        name: String,
        argumentsJSON: String,
        toolCallID: String,
        context: ProjectAgentContext,
        access: AgentToolAccess = .full,
        maxResultCharacters: Int = maxToolResultCharacters
    ) -> ToolExecutionResult {
        // Checked here as well as in the schemas: models sometimes call tools they weren't
        // offered, and read-only modes must hold regardless.
        guard !isKnownTool(name) || isPermitted(name, access: access) else {
            return .text("Error: '\(name)' is not available because the current mode is read-only. Do not try it again. Describe the change instead.")
        }

        // Every text result passes through one ceiling — no individual tool can overflow
        // the conversation, regardless of what it found on disk.
        let ceiling = max(1_000, maxResultCharacters)

        let result = executeUnbounded(
            name: name,
            argumentsJSON: argumentsJSON,
            toolCallID: toolCallID,
            context: context,
            characterLimit: ceiling
        )

        guard case .text(let text) = result, text.count > ceiling else {
            return result
        }

        return .text(String(text.prefix(ceiling)) + "\n\n… [result truncated. Narrow the request — read a line range, or filter the search — to see more.]")
    }

    /// Shortens command output for the model by removing the middle. Unlike file reads, the
    /// end matters most: that's where build errors and test results are.
    static func clippedCommandOutput(_ text: String, limit: Int) -> String {
        guard text.count > limit, limit > 0 else {
            return text
        }

        let headCount = limit / 4
        let tailCount = limit - headCount
        let omitted = text.count - headCount - tailCount

        return String(text.prefix(headCount))
            + "\n\n… [\(omitted.formatted()) characters omitted] …\n\n"
            + String(text.suffix(tailCount))
    }

    private static func executeUnbounded(
        name: String,
        argumentsJSON: String,
        toolCallID: String,
        context: ProjectAgentContext,
        characterLimit: Int
    ) -> ToolExecutionResult {
        let parsed = (try? JSONSerialization.jsonObject(
            with: Data(argumentsJSON.utf8)
        )) as? [String: Any]

        // Usually a reply that hit its length limit partway through a call. Saying only that an
        // argument is missing makes the model send the same long call again.
        guard parsed != nil || argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .text("Error: the arguments for '\(name)' weren’t valid JSON, probably because the reply was cut off by its length limit. Nothing was done. Send a shorter call: for a big change, use several str_replace calls, or write the file in smaller parts.")
        }

        let arguments = parsed ?? [:]

        switch name {
        case "read_file":
            return .text(readFile(arguments: arguments, context: context, characterLimit: characterLimit))
        case "list_directory":
            return .text(listDirectory(arguments: arguments, context: context))
        case "find_files":
            return .text(findFiles(arguments: arguments, context: context))
        case "search_files":
            return .text(searchFiles(arguments: arguments, context: context))
        case "semantic_search":
            return .text(semanticSearch(arguments: arguments, context: context))
        case "str_replace":
            return strReplace(arguments: arguments, toolCallID: toolCallID, context: context)
        case "edit_file":
            return editFile(arguments: arguments, toolCallID: toolCallID, context: context)
        case "delete_file":
            return deleteFile(arguments: arguments, toolCallID: toolCallID, context: context)
        case "move_file":
            return moveFile(arguments: arguments, toolCallID: toolCallID, context: context)
        case "run_terminal_command":
            return runTerminalCommand(arguments: arguments, toolCallID: toolCallID)
        case AgentTodoList.toolName:
            return .text(AgentTodoList.resultText(argumentsJSON: argumentsJSON))
        default:
            return .text("Unknown tool: \(name)")
        }
    }

    /// Outcome of writing an approved edit to disk. `.permissionDenied` is called out
    /// separately so the caller can re-request folder access and retry.
    nonisolated enum EditWriteResult: Sendable {
        case applied(AppliedFileEdit)
        case permissionDenied
        /// The file changed after the edit was proposed and the edit no longer fits. Nothing
        /// was written.
        case conflict(String)
        case failure(String)

        /// What the model is told happened.
        var message: String {
            switch self {
            case .applied(let edit):
                if edit.movedFrom != nil {
                    return "File moved."
                }

                return edit.newContent == nil ? "File deleted. It's in the Trash." : "File written successfully."
            case .permissionDenied:
                return "Error writing file: Mayu Echo does not have write access to this folder."
            case .conflict(let message), .failure(let message):
                return message
            }
        }
    }

    /// Writes an approved edit to disk, as long as it still fits the file's current content.
    static func applyEdit(_ proposal: ProjectFileEditProposal, context: ProjectAgentContext) -> EditWriteResult {
        withSecurityScope(context: context) {
            let current: String?

            switch readCurrentContent(atPath: proposal.path) {
            case .missing:
                current = nil
            case .text(let text):
                current = text
            case .unreadable:
                return .conflict("Error: this file exists but isn't readable as text, so it was not changed.")
            }

            let newContent: String

            switch rebasedContent(for: proposal, current: current) {
            case .success(let content):
                newContent = content
            case .failure(let conflict):
                return .conflict(conflict.message)
            }

            do {
                let url = URL(fileURLWithPath: proposal.path)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )

                // Write in place (not atomically) so the write stays within the folder's
                // security-scoped bookmark rather than creating a separate temp file.
                try Data(newContent.utf8).write(to: url, options: [])

                return .applied(AppliedFileEdit(
                    path: proposal.path,
                    originalContent: current,
                    newContent: newContent
                ))
            } catch let error as NSError {
                if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteNoPermissionError {
                    return .permissionDenied
                }
                return .failure("Error writing file: \(error.localizedDescription)")
            }
        }
    }

    /// Carries out an approved delete or move, as long as the file is still the one that was
    /// proposed. Deleting moves it to the Trash, so it can still be recovered by hand.
    static func applyMove(_ proposal: ProjectFileMoveProposal, context: ProjectAgentContext) -> EditWriteResult {
        let action = proposal.destination == nil ? "deleted" : "moved"

        return withSecurityScope(context: context) {
            guard case .text(let current) = readCurrentContent(atPath: proposal.path),
                  current == proposal.content else {
                return .conflict("Error: the file changed or went away after this was proposed, so it was NOT \(action). Read it again before deciding what to do with it.")
            }

            let url = URL(fileURLWithPath: proposal.path)

            do {
                guard let destination = proposal.destination else {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    return .applied(AppliedFileEdit(path: proposal.path, originalContent: current, newContent: nil))
                }

                guard isFree(destination, for: proposal.path) else {
                    return .conflict("Error: a file now exists at the new path, so nothing was moved. move_file never overwrites a file.")
                }

                let destinationURL = URL(fileURLWithPath: destination)
                try FileManager.default.createDirectory(
                    at: destinationURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try FileManager.default.moveItem(at: url, to: destinationURL)

                return .applied(AppliedFileEdit(
                    path: destination,
                    originalContent: current,
                    newContent: current,
                    movedFrom: proposal.path
                ))
            } catch let error as NSError {
                if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteNoPermissionError {
                    return .permissionDenied
                }
                return .failure("Error: the file was not \(action). \(error.localizedDescription)")
            }
        }
    }

    /// Whether a file could go to `path` without replacing anything. Its own name in different
    /// capitals counts as free: on most Macs that's the same file, so the move is a rename.
    private static func isFree(_ path: String, for source: String) -> Bool {
        var destinationInfo = stat()

        // Not following links, so a link that points nowhere still counts as something there.
        guard lstat(path, &destinationInfo) == 0 else {
            return true
        }

        var sourceInfo = stat()

        return path.caseInsensitiveCompare(source) == .orderedSame
            && lstat(source, &sourceInfo) == 0
            && sourceInfo.st_dev == destinationInfo.st_dev
            && sourceInfo.st_ino == destinationInfo.st_ino
    }

    nonisolated struct EditConflict: Error, Sendable {
        let message: String
    }

    /// Works out what to write, given what's on disk *now*. Pure, so the rules that prevent
    /// lost changes can be tested directly.
    static func rebasedContent(
        for proposal: ProjectFileEditProposal,
        current: String?
    ) -> Result<String, EditConflict> {
        // Nothing changed while it was waiting, so the approved diff is exactly right.
        if current == proposal.originalContent {
            return .success(proposal.proposedContent)
        }

        guard let replacement = proposal.replacement, let current else {
            return .failure(EditConflict(message: "Error: the file changed after this edit was proposed, so it was NOT applied, to avoid overwriting those changes. Read the file again and make a new edit based on its current content."))
        }

        guard current.components(separatedBy: replacement.oldText).count - 1 == 1 else {
            return .failure(EditConflict(message: "Error: the file changed after this edit was proposed, and 'old_str' no longer matches exactly one place, so the edit was NOT applied. Read the file again and make a new edit."))
        }

        return .success(current.replacingOccurrences(of: replacement.oldText, with: replacement.newText))
    }

    private enum CurrentContent {
        case missing
        case text(String)
        case unreadable
    }

    /// Keeps "doesn't exist" separate from "exists but can't be read". Treating a binary file
    /// as missing would let an edit overwrite it as though it were new.
    private static func readCurrentContent(atPath path: String) -> CurrentContent {
        guard FileManager.default.fileExists(atPath: path) else {
            return .missing
        }

        guard let data = ProjectFileAccess.boundedData(atPath: path, maxBytes: maxReadableFileBytes),
              let text = String(data: data, encoding: .utf8) else {
            return .unreadable
        }

        return .text(text)
    }

    // MARK: - Checkpoints

    nonisolated enum RestoreResult: Sendable, Equatable {
        case restored
        /// The file has changed since the agent last wrote it, so it was left alone.
        case skipped
        case permissionDenied
        case failed(String)
    }

    /// Whether a file is still exactly as the agent left it, and so is safe to restore.
    static func canRestore(_ restoration: FileRestoration, context: ProjectAgentContext) -> Bool {
        let location = restoration.location

        guard !restoration.hasOutsideChanges,
              resolveSafePath(restoration.path, context: context) == restoration.path,
              resolveSafePath(location, context: context) == location else {
            return false
        }

        return withSecurityScope(context: context) {
            switch (readCurrentContent(atPath: location), restoration.expectedContent) {
            case (.text(let current), let expected?) where current == expected:
                // A file that was moved can only go back if nothing has taken its old place.
                return restoration.movedTo.map { isFree(restoration.path, for: $0) } ?? true
            case (.missing, nil):
                // The agent deleted it, and nothing has been put there since.
                return true
            default:
                return false
            }
        }
    }

    /// Puts a file back to its checkpoint content. Checks it again right before writing, in
    /// case it changed while the confirmation was on screen.
    static func restore(_ restoration: FileRestoration, context: ProjectAgentContext) -> RestoreResult {
        guard canRestore(restoration, context: context) else {
            return .skipped
        }

        return withSecurityScope(context: context) {
            let url = URL(fileURLWithPath: restoration.path)

            do {
                // A file that was deleted or moved may have left no folder behind.
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )

                if let movedTo = restoration.movedTo {
                    try FileManager.default.moveItem(at: URL(fileURLWithPath: movedTo), to: url)
                }

                if let targetContent = restoration.targetContent {
                    // A file that was only moved already has the right content.
                    if targetContent != restoration.expectedContent {
                        try Data(targetContent.utf8).write(to: url, options: [])
                    }
                } else {
                    // The agent created this file. Use the Trash so it can still be recovered.
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                }

                return .restored
            } catch let error as NSError {
                if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteNoPermissionError {
                    return .permissionDenied
                }
                return .failed(error.localizedDescription)
            }
        }
    }

    /// - Parameter characterLimit: The most this call may return. Lines are shown whole up to
    ///   it, with room left for the note that says where to read on from. Cut off after the
    ///   fact, that note was lost, along with which lines had been shown.
    private static func readFile(arguments: [String: Any], context: ProjectAgentContext, characterLimit: Int) -> String {
        let lineBudget = max(500, min(characterLimit, maxToolResultCharacters) - 150)

        guard let relativePath = arguments["path"] as? String else {
            return "Error: missing 'path' argument."
        }

        guard let resolvedPath = resolveSafePath(relativePath, context: context) else {
            return "Error: '\(relativePath)' is outside the project or invalid."
        }

        let requestedOffset = max(1, intArgument(arguments["offset"]) ?? 1)
        let requestedLimit = max(1, intArgument(arguments["limit"]) ?? defaultReadLineLimit)

        return withSecurityScope(context: context) {
            var isDirectory: ObjCBool = false

            guard FileManager.default.fileExists(atPath: resolvedPath, isDirectory: &isDirectory) else {
                return "Error: '\(relativePath)' does not exist."
            }

            guard !isDirectory.boolValue else {
                return "Error: '\(relativePath)' is a folder. Use list_directory to see what's in it."
            }

            guard let data = ProjectFileAccess.boundedData(atPath: resolvedPath, maxBytes: maxReadOnlyFileBytes) else {
                return "Error: '\(relativePath)' is too large to read (over 64MB), or can't be read."
            }

            guard let text = String(data: data, encoding: .utf8) else {
                return "Error: '\(relativePath)' is not a text file, or its text isn't UTF-8."
            }

            // Room for the note that says where to read on from, which would otherwise be cut
            // off, and the model would skip what wasn't shown.
            let characterBudget = max(500, min(characterLimit, maxToolResultCharacters) - 200)

            // Minified files are one huge line, so lines are no use for paging.
            if let charOffset = intArgument(arguments["char_offset"]) {
                let count = min(intArgument(arguments["char_count"]) ?? LargeFileReading.defaultCharacterCount, characterBudget)
                return LargeFileReading.characterWindow(of: text, path: relativePath, offset: max(charOffset, 0), count: count)
            }

            // Counted as bytes: splitting a big log into a string a line, for every page read,
            // took several times the file's size.
            let newline = UInt8(ascii: "\n")
            let totalLines = text.utf8.reduce(1) { $1 == newline ? $0 + 1 : $0 }
            // A file with one long line among thousands still has lines to read by, when some
            // of them were asked for.
            let asksForSomeLines = requestedOffset > 1 || (arguments["limit"] != nil && requestedLimit < totalLines)

            if !asksForSomeLines, LargeFileReading.hasLongLines(text) {
                // Only for smaller files: reading one into objects takes several times its size.
                if (relativePath as NSString).pathExtension.lowercased() == "json",
                   data.count <= 8_000_000,
                   let outline = LargeFileReading.jsonOutline(data, path: relativePath, characterLimit: characterBudget) {
                    return outline
                }

                return LargeFileReading.characterWindow(
                    of: text,
                    path: relativePath,
                    offset: 0,
                    count: min(LargeFileReading.defaultCharacterCount, characterBudget)
                ) + "\n(This file has very long lines, so it's shown by character position.)"
            }

            guard requestedOffset <= totalLines else {
                return "Error: '\(relativePath)' has only \(totalLines) lines, but offset \(requestedOffset) was requested."
            }

            let startIndex = requestedOffset - 1
            // Clamped before adding, so a huge requested limit can't overflow.
            let endIndex = startIndex + min(requestedLimit, totalLines - startIndex)
            // Cut as bytes too, and only as far as the page.
            let lines = text.utf8.split(separator: newline, maxSplits: endIndex, omittingEmptySubsequences: false)
            // Number the lines so the model can reason about and cite exact locations. Whole
            // lines only, up to the size limit, so "read on from here" never skips any.
            var shown: [String] = []
            var characters = 0
            // One line asked for on its own gets all the room there is.
            let lineLength = endIndex - startIndex == 1 ? lineBudget - 150 : LargeFileReading.longLineLength

            for index in startIndex..<endIndex {
                var line = String(decoding: lines[index], as: UTF8.self)

                if line.count > lineLength {
                    let rest = line.count - lineLength
                    let position = text.distance(from: text.startIndex, to: lines[index].startIndex) + lineLength
                    line = String(line.prefix(lineLength)) + "… [\(rest.formatted()) more characters in this line. Read them with char_offset: \(position).]"
                }

                let numbered = "\(index + 1)\t\(line)"

                // The first line is always shown, so reading on can't get stuck.
                if !shown.isEmpty, characters + numbered.count + 1 > lineBudget {
                    break
                }

                shown.append(numbered)
                characters += numbered.count + 1
            }

            let shownEnd = startIndex + shown.count
            var rendered = shown.joined(separator: "\n")

            if shownEnd < totalLines {
                rendered += "\n\n… \(totalLines - shownEnd) more lines. Read them with offset: \(shownEnd + 1)."
            }

            return rendered
        }
    }

    /// Tool arguments arrive as loosely-typed JSON, so an integer may decode as Int, Double,
    /// or even a numeric String depending on the model.
    ///
    /// The model can send any number, so the result is clamped: `Int(_:)` traps on a Double
    /// that's infinite, NaN, or out of range, and a huge Int would overflow later arithmetic.
    private static func intArgument(_ value: Any?) -> Int? {
        let limit = 1_000_000_000

        if let intValue = value as? Int {
            return min(max(intValue, -limit), limit)
        }

        if let doubleValue = value as? Double {
            guard doubleValue.isFinite else {
                return nil
            }

            return Int(min(max(doubleValue, -Double(limit)), Double(limit)))
        }

        if let stringValue = value as? String {
            return Int(stringValue).map { min(max($0, -limit), limit) }
        }

        return nil
    }

    private static func listDirectory(arguments: [String: Any], context: ProjectAgentContext) -> String {
        let relativePath = (arguments["path"] as? String) ?? ""

        guard let resolvedPath = resolveSafePath(relativePath, context: context) else {
            return "Error: '\(relativePath)' is outside the project or invalid."
        }

        return withSecurityScope(context: context) {
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: resolvedPath) else {
                return "Error: could not list '\(relativePath.isEmpty ? "." : relativePath)'."
            }

            let visible = entries
                .compactMap { entry -> String? in
                    var isDirectory: ObjCBool = false
                    let path = (resolvedPath as NSString).appendingPathComponent(entry)
                    FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)

                    guard !isHiddenEntry(entry, isDirectory: isDirectory.boolValue) else {
                        return nil
                    }

                    // So a folder isn't taken for a file, and read.
                    return isDirectory.boolValue ? entry + "/" : entry
                }
                .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

            return visible.isEmpty ? "(empty directory)" : visible.joined(separator: "\n")
        }
    }

    // MARK: - Project-wide exploration (find / search)

    /// Directories and file types skipped when walking the project, so scans stay fast and
    /// don't drown in build artifacts, dependencies, or binary blobs.
    private static let ignoredDirectoryNames: Set<String> = [
        ".git", ".build", ".swiftpm", ".vscode", "build", "DerivedData",
        "node_modules", "Pods", ".index-build", "vendor", ".next", "dist", "out",
        "target", "venv", "__pycache__", "Carthage", "coverage"
    ]

    /// Folders starting with a dot that hold things the agent is asked about, like CI
    /// workflows. Other dot-folders are caches and tool state.
    private static let visibleDotDirectoryNames: Set<String> = [
        ".github", ".gitlab", ".circleci", ".husky", ".devcontainer", ".cursor", ".claude"
    ]

    /// Whether listing, finding and searching leave an entry out. Dotfiles like
    /// `.gitlab-ci.yml` and `.swiftlint.yml` are part of the project; files that usually hold
    /// secrets, and Finder's own, stay out.
    static func isHiddenEntry(_ name: String, isDirectory: Bool) -> Bool {
        guard name.hasPrefix(".") else {
            return false
        }

        if isDirectory {
            return !visibleDotDirectoryNames.contains(name)
        }

        let lowered = name.lowercased()
        return lowered == ".ds_store" || lowered == ".localized" || lowered.hasPrefix(".env")
            || [".netrc", ".npmrc", ".pypirc", ".htpasswd"].contains(lowered)
            || lowered.hasPrefix("._")
    }

    private static let binaryFileExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "bmp", "tiff", "webp", "heic", "ico", "svg",
        "pdf", "zip", "gz", "tar", "mp4", "mov", "mp3", "wav", "ttf", "otf",
        "woff", "woff2", "a", "o", "dylib", "so", "framework", "xcarchive",
        "car", "nib", "storyboardc", "bin", "dat", "sqlite", "db", "lock"
    ]

    private static let maxFilesToScan = 4_000
    /// Big data files are searched too. Most files are far smaller.
    private static let maxSearchableFileBytes = 32_000_000

    private static func findFiles(arguments: [String: Any], context: ProjectAgentContext) -> String {
        let nameFilter = (arguments["name_contains"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let relativePath = (arguments["path"] as? String) ?? ""

        guard let rootPath = resolveSafePath(relativePath, context: context) else {
            return "Error: '\(relativePath)' is outside the project or invalid."
        }

        return withSecurityScope(context: context) {
            let (files, sawEveryFile) = projectFiles(under: rootPath)
            let stoppedEarly = sawEveryFile ? "" : scanLimitNote
            let projectRoot = context.rootPath

            let matches = files.compactMap { fullPath -> String? in
                let name = (fullPath as NSString).lastPathComponent.lowercased()

                if let nameFilter, !nameFilter.isEmpty, !name.contains(nameFilter) {
                    return nil
                }

                return relativeDisplayPath(fullPath, projectRoot: projectRoot)
            }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

            guard !matches.isEmpty else {
                return "No files found\(nameFilter.map { $0.isEmpty ? "" : " matching '\($0)'" } ?? "")." + stoppedEarly
            }

            let capped = matches.prefix(500)
            var output = capped.joined(separator: "\n")

            if matches.count > capped.count {
                output += "\n… and \(matches.count - capped.count) more."
            }

            return output + stoppedEarly
        }
    }

    /// Builds the project's search index ahead of the agent's first `semantic_search`. Cheap
    /// once it's built: only files that changed are read again.
    static func warmUpSemanticIndex(context: ProjectAgentContext) {
        withSecurityScope(context: context) {
            CodebaseIndex.shared(for: context.rootPath).warmUp(files: projectFiles(under: context.rootPath).files)
        }
    }

    private static func semanticSearch(arguments: [String: Any], context: ProjectAgentContext) -> String {
        guard let query = (arguments["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return "Error: 'semantic_search' requires a non-empty 'query' argument."
        }

        let limit = min(max(intArgument(arguments["limit"]) ?? 8, 1), 20)
        let index = CodebaseIndex.shared(for: context.rootPath)

        return withSecurityScope(context: context) {
            let (files, sawEveryFile) = projectFiles(under: context.rootPath)
            let results = index.search(query, in: files, projectRoot: context.rootPath, limit: limit)
            let size = index.size
            let method = CodebaseIndex.hasEmbeddings ? "by meaning and words" : "by words (this Mac has no sentence embeddings)"
            let footer = "\n\n(Searched \(size.sections.formatted()) sections of \(size.files.formatted()) files, \(method).)" + (sawEveryFile ? "" : scanLimitNote)

            guard !results.isEmpty else {
                return "Nothing matched “\(query)”. Try other words, or search_files for exact text." + footer
            }

            let body = results.map { result in
                "\(result.path):\(result.startLine)-\(result.endLine)\n\(result.preview)"
            }.joined(separator: "\n\n")

            return "\(results.count) sections for “\(query)”, best first:\n\n" + body + footer
        }
    }

    private static func searchFiles(arguments: [String: Any], context: ProjectAgentContext) -> String {
        guard let query = arguments["query"] as? String, !query.isEmpty else {
            return "Error: 'search_files' requires a non-empty 'query' argument."
        }

        let isRegex = arguments["is_regex"] as? Bool ?? false
        let relativePath = (arguments["path"] as? String) ?? ""
        let extensionFilter = (arguments["file_extension"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: ".", with: "")

        guard let rootPath = resolveSafePath(relativePath, context: context) else {
            return "Error: '\(relativePath)' is outside the project or invalid."
        }

        let regex: NSRegularExpression?
        if isRegex {
            // Lines are matched one at a time, but each file is first checked as a whole, so
            // ^ and $ have to match at every line for that check to find the same lines.
            guard let compiled = try? NSRegularExpression(pattern: query, options: [.caseInsensitive, .anchorsMatchLines]) else {
                return "Error: '\(query)' is not a valid regular expression."
            }
            regex = compiled
        } else {
            regex = nil
        }

        return withSecurityScope(context: context) {
            let projectRoot = context.rootPath
            let (files, sawEveryFile) = projectFiles(under: rootPath)
            let stoppedEarly = sawEveryFile ? "" : scanLimitNote
            // A file named as the path is searched whatever its extension. In a wider search,
            // lock files are left out, since their matches would crowd out everything else.
            let isOneFile = files == [rootPath]
            // Text that might have held a match, but wasn't looked at.
            var notSearched: [String] = []

            var resultLines: [String] = []
            var matchCount = 0
            var filesWithMatches = 0
            let matchCap = 200
            // A pattern like `.*name` takes time that grows with the square of a line's length,
            // which in a minified file is hours. Files that take too long are named instead.
            let matcher = LineMatcher(query: query, regex: regex, deadline: Date() + searchTimeLimit)
            var tookTooLong: [String] = []

            /// Looks through one file. Returns an answer that ends the search, if there is one.
            func search(_ fullPath: String) -> String? {
                let ext = (fullPath as NSString).pathExtension.lowercased()

                if let extensionFilter, !extensionFilter.isEmpty, ext != extensionFilter {
                    return nil
                }

                if binaryFileExtensions.contains(ext), !isOneFile {
                    if ext == "lock" {
                        notSearched.append(relativeDisplayPath(fullPath, projectRoot: projectRoot))
                    }

                    return nil
                }

                guard let data = ProjectFileAccess.boundedData(
                    atPath: fullPath,
                    maxBytes: isOneFile ? maxReadOnlyFileBytes : maxSearchableFileBytes
                ) else {
                    if isOneFile {
                        return "Error: '\(relativePath)' is too large to search (over 64MB), or can't be read."
                    }

                    notSearched.append(relativeDisplayPath(fullPath, projectRoot: projectRoot))
                    return nil
                }

                // A NUL byte near the start means it's binary, even with a text-like extension.
                guard !data.prefix(8_192).contains(0), let contents = String(data: data, encoding: .utf8) else {
                    if isOneFile {
                        return "Error: '\(relativePath)' is not a text file, or its text isn't UTF-8, so it wasn't searched."
                    }

                    return nil
                }

                let displayPath = relativeDisplayPath(fullPath, projectRoot: projectRoot)
                matcher.startFile()

                // Most files don't match at all. Checking the whole file first skips splitting
                // it into lines and matching each one.
                guard matcher.matches(contents) else {
                    if matcher.ranOutOfTime {
                        tookTooLong.append(displayPath)
                    }

                    return nil
                }

                var fileHadMatch = false

                // Where each line starts in the file, in characters, as read_file's char_offset
                // counts. A CR LF is one character there, but two in a split-off line.
                var nextLineStart = 0

                for (index, line) in contents.components(separatedBy: "\n").enumerated() {
                    let lineStart = nextLineStart
                    nextLineStart += line.count + (line.last == "\r" ? 0 : 1)

                    guard matcher.matches(line) else {
                        if matcher.ranOutOfTime {
                            tookTooLong.append(displayPath)
                            break
                        }

                        continue
                    }

                    // A minified file is one huge line: show each match with the text around it.
                    if line.count > LargeFileReading.longLineLength {
                        let snippets = LargeFileReading.matchSnippets(
                            in: line,
                            matcher: matcher,
                            limit: matchCap - matchCount
                        )

                        for snippet in snippets {
                            resultLines.append("\(displayPath):\(index + 1) (char_offset \(lineStart + snippet.column)): \(snippet.snippet)")
                        }

                        matchCount += snippets.count
                        fileHadMatch = fileHadMatch || !snippets.isEmpty

                        if matchCount >= matchCap {
                            break
                        }

                        continue
                    }

                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    let snippet = trimmed.count > 200 ? String(trimmed.prefix(200)) + "…" : trimmed
                    resultLines.append("\(displayPath):\(index + 1): \(snippet)")
                    matchCount += 1
                    fileHadMatch = true

                    if matchCount >= matchCap {
                        break
                    }
                }

                if fileHadMatch {
                    filesWithMatches += 1
                }

                return nil
            }

            for fullPath in files {
                // The user pressed Stop, so nobody is waiting for the answer.
                if Task.isCancelled {
                    return "Stopped."
                }

                // Each file is let go of before the next is read. Otherwise all of them stayed in
                // memory until the search was over.
                if let answer = autoreleasepool(invoking: { search(fullPath) }) {
                    return answer
                }

                if matchCount >= matchCap {
                    resultLines.append("… stopped at \(matchCap) matches. Narrow the search (add a path or file_extension) for more.")
                    break
                }

                if matcher.isPastDeadline {
                    resultLines.append("… stopped after \(Int(searchTimeLimit)) seconds, before every file was searched. Use a simpler pattern, or narrow the search (add a path or file_extension).")
                    break
                }
            }

            let slow = tookTooLong.isEmpty
                ? ""
                : "\n(The pattern took too long in \(tookTooLong.prefix(5).joined(separator: ", "))\(tookTooLong.count > 5 ? " and \(tookTooLong.count - 5) more" : ""), so matches there may be missing. A pattern without a leading .* is much quicker.)"

            guard !resultLines.isEmpty else {
                let shown = notSearched.sorted().prefix(5).joined(separator: ", ")
                let more = notSearched.count > 5 ? " and \(notSearched.count - 5) more" : ""
                let skipped = notSearched.isEmpty
                    ? ""
                    : "\n(Not searched, being lock files or very large: \(shown)\(more). Give one as `path` to look inside it.)"
                return "No matches for '\(query)'." + stoppedEarly + skipped + slow
            }

            let header = "\(matchCount) match\(matchCount == 1 ? "" : "es") in \(filesWithMatches) file\(filesWithMatches == 1 ? "" : "s"):\n"
            return header + resultLines.joined(separator: "\n") + stoppedEarly + slow
        }
    }

    /// How long one search may take in all.
    private static let searchTimeLimit: TimeInterval = 30

    /// Added to a result when the walk stopped at the limit, so "no matches" isn't taken to
    /// mean the whole project.
    private static let scanLimitNote = "\n(Only the first \(maxFilesToScan) files were looked through, so this may be incomplete. Give a `path` to look in one folder.)"

    /// Recursively collects readable file paths under `rootPath`, skipping ignored
    /// directories and hidden files. Caller must already hold the security scope.
    ///
    /// - Returns: The files, and whether that's all of them. False if it stopped at the limit.
    private static func projectFiles(under rootPath: String) -> (files: [String], sawEveryFile: Bool) {
        let fileManager = FileManager.default
        var isFolder: ObjCBool = false

        // A path to one file looks through just that file.
        if fileManager.fileExists(atPath: rootPath, isDirectory: &isFolder), !isFolder.boolValue {
            return ([rootPath], true)
        }

        var results: [String] = []
        var stack = [rootPath]

        while let current = stack.popLast() {
            guard results.count < maxFilesToScan else {
                return (results, false)
            }

            guard let entries = try? fileManager.contentsOfDirectory(atPath: current) else {
                continue
            }

            for entry in entries {
                // Checked here too: one folder can hold far more files than the limit.
                guard results.count < maxFilesToScan else {
                    return (results, false)
                }

                let fullPath = (current as NSString).appendingPathComponent(entry)
                var isDirectory: ObjCBool = false

                guard fileManager.fileExists(atPath: fullPath, isDirectory: &isDirectory),
                      !isHiddenEntry(entry, isDirectory: isDirectory.boolValue) else {
                    continue
                }

                if isDirectory.boolValue {
                    if !ignoredDirectoryNames.contains(entry),
                       !ProjectFileAccess.isSymbolicLink(atPath: fullPath) {
                        stack.append(fullPath)
                    }
                } else if !ProjectFileAccess.isSymbolicLink(atPath: fullPath) {
                    // A linked file can be anywhere, and reading it would be refused anyway.
                    results.append(fullPath)
                }
            }
        }

        return (results, true)
    }

    private static func relativeDisplayPath(_ fullPath: String, projectRoot: String) -> String {
        let root = projectRoot.hasSuffix("/") ? projectRoot : projectRoot + "/"
        if fullPath.hasPrefix(root) {
            return String(fullPath.dropFirst(root.count))
        }
        return (fullPath as NSString).lastPathComponent
    }

    private static func editFile(
        arguments: [String: Any],
        toolCallID: String,
        context: ProjectAgentContext
    ) -> ToolExecutionResult {
        guard let relativePath = arguments["path"] as? String,
              let content = arguments["content"] as? String else {
            return .text("Error: 'edit_file' requires 'path' and 'content' arguments.")
        }

        guard let resolvedPath = resolveSafePath(relativePath, context: context) else {
            return .text("Error: '\(relativePath)' is outside the project or invalid.")
        }

        guard !isInsideGitFolder(resolvedPath, context: context) else {
            return .text(gitFolderError)
        }

        let originalContent: String?

        switch withSecurityScope(context: context, { readCurrentContent(atPath: resolvedPath) }) {
        case .missing:
            originalContent = nil
        case .text(let text):
            originalContent = text
        case .unreadable:
            return .text("Error: '\(relativePath)' is a folder, is too large (over 8MB), or isn't a text file, so it can't be edited.")
        }

        return .pendingEdit(
            ProjectFileEditProposal(
                id: UUID(),
                path: resolvedPath,
                originalContent: originalContent,
                // A file with Windows line endings keeps them.
                proposedContent: originalContent.map { usesWindowsLineEndings($0) } == true
                    ? withWindowsLineEndings(content)
                    : content,
                toolCallID: toolCallID
            )
        )
    }

    // MARK: - Deleting and moving

    private static func deleteFile(
        arguments: [String: Any],
        toolCallID: String,
        context: ProjectAgentContext
    ) -> ToolExecutionResult {
        guard let relativePath = arguments["path"] as? String else {
            return .text("Error: 'delete_file' requires a 'path' argument.")
        }

        switch movableFile(relativePath, tool: "delete_file", context: context) {
        case .failure(let refusal):
            return .text(refusal.message)
        case .success(let file):
            return .pendingMove(ProjectFileMoveProposal(
                id: UUID(),
                path: file.path,
                destination: nil,
                content: file.content,
                toolCallID: toolCallID
            ))
        }
    }

    private static func moveFile(
        arguments: [String: Any],
        toolCallID: String,
        context: ProjectAgentContext
    ) -> ToolExecutionResult {
        guard let from = arguments["from"] as? String, let to = arguments["to"] as? String else {
            return .text("Error: 'move_file' requires 'from' and 'to' arguments.")
        }

        guard let destination = resolveSafePath(to, context: context) else {
            return .text("Error: '\(to)' is outside the project or invalid.")
        }

        guard !isInsideGitFolder(destination, context: context) else {
            return .text(gitFolderError)
        }

        let file: (path: String, content: String)

        switch movableFile(from, tool: "move_file", context: context) {
        case .failure(let refusal):
            return .text(refusal.message)
        case .success(let found):
            file = found
        }

        guard file.path != destination else {
            return .text("Error: 'from' and 'to' are the same path, so there is nothing to move.")
        }

        let refusal: String? = withSecurityScope(context: context) {
            var isDirectory: ObjCBool = false
            let isFolder = FileManager.default.fileExists(atPath: destination, isDirectory: &isDirectory)
                && isDirectory.boolValue

            // "Sources/" is how `mv` is told to keep the name, but here 'to' is the whole path.
            if isFolder || to.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("/") {
                return "Error: '\(to)' is a folder. Give the file's whole new path, including its name."
            }

            return isFree(destination, for: file.path)
                ? nil
                : "Error: '\(to)' already exists, and move_file never overwrites a file. Choose another path, or delete that file first if this one should replace it."
        }

        if let refusal {
            return .text(refusal)
        }

        return .pendingMove(ProjectFileMoveProposal(
            id: UUID(),
            path: file.path,
            destination: destination,
            content: file.content,
            toolCallID: toolCallID
        ))
    }

    /// The file a delete or move is about: one text file in the project. Text only, because
    /// its content is what tells whether it changed later, and what puts a deleted file back.
    private static func movableFile(
        _ relativePath: String,
        tool: String,
        context: ProjectAgentContext
    ) -> Result<(path: String, content: String), EditConflict> {
        guard let path = resolveSafePath(relativePath, context: context) else {
            return .failure(EditConflict(message: "Error: '\(relativePath)' is outside the project or invalid."))
        }

        guard !isInsideGitFolder(path, context: context) else {
            return .failure(EditConflict(message: gitFolderError))
        }

        return withSecurityScope(context: context) {
            var isDirectory: ObjCBool = false

            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
                return .failure(EditConflict(message: "Error: '\(relativePath)' does not exist."))
            }

            guard !isDirectory.boolValue else {
                return .failure(EditConflict(message: "Error: '\(relativePath)' is a folder. \(tool) works on one file at a time, not on folders."))
            }

            // Moving a link can break it, and putting one back would write a plain file.
            guard !ProjectFileAccess.isSymbolicLink(atPath: path) else {
                return .failure(EditConflict(message: "Error: '\(relativePath)' is a symbolic link, which \(tool) doesn't handle."))
            }

            guard case .text(let content) = readCurrentContent(atPath: path) else {
                return .failure(EditConflict(message: "Error: '\(relativePath)' isn't a text file, or is too large (over 8MB). \(tool) only handles text files, so that what it does can always be undone."))
            }

            return .success((path, content))
        }
    }

    // MARK: - Edit safety

    private static let gitFolderError = "Error: files inside .git can't be edited, deleted, or moved, because Git runs what some of them say. Use git commands instead."

    /// Git's own folder holds settings and hooks that run programs, so an edit there could
    /// run a command without asking.
    ///
    /// Its real location is checked too: a link in the project such as `hooks -> .git/hooks`
    /// would otherwise lead an edit into it.
    private static func isInsideGitFolder(_ path: String, context: ProjectAgentContext) -> Bool {
        func isInGit(_ path: String) -> Bool {
            (path as NSString).pathComponents.contains { $0.caseInsensitiveCompare(".git") == .orderedSame }
        }

        return isInGit(path) || withSecurityScope(context: context) {
            isInGit(realPath(of: URL(fileURLWithPath: path)))
        }
    }

    /// Whether every line of the text ends the Windows way (CR LF).
    static func usesWindowsLineEndings(_ text: String) -> Bool {
        var lineFeeds = 0
        var pairs = 0
        var previous: UInt8 = 0

        for byte in text.utf8 {
            if byte == 0x0A {
                lineFeeds += 1

                if previous == 0x0D {
                    pairs += 1
                }
            }

            previous = byte
        }

        return pairs > 0 && pairs == lineFeeds
    }

    /// Models write plain line breaks. This changes them to Windows ones, unless the text
    /// already has some.
    static func withWindowsLineEndings(_ text: String) -> String {
        text.utf8.contains(0x0D) ? text : text.replacingOccurrences(of: "\n", with: "\r\n", options: .literal)
    }

    /// Surgical edit: replace one exact, unique snippet inside an existing file. Produces
    /// the same `ProjectFileEditProposal` as `editFile` (full original + full proposed
    /// content) so the approval/apply pipeline is identical, but the model only had to
    /// supply the changed snippet instead of the whole file.
    private static func strReplace(
        arguments: [String: Any],
        toolCallID: String,
        context: ProjectAgentContext
    ) -> ToolExecutionResult {
        guard let relativePath = arguments["path"] as? String,
              let oldStr = arguments["old_str"] as? String,
              let newStr = arguments["new_str"] as? String else {
            return .text("Error: 'str_replace' requires 'path', 'old_str', and 'new_str' arguments.")
        }

        guard let resolvedPath = resolveSafePath(relativePath, context: context) else {
            return .text("Error: '\(relativePath)' is outside the project or invalid.")
        }

        guard !isInsideGitFolder(resolvedPath, context: context) else {
            return .text(gitFolderError)
        }

        guard !oldStr.isEmpty else {
            return .text("Error: 'old_str' must not be empty. Use edit_file to create or fully replace a file.")
        }

        let originalContent = withSecurityScope(context: context) {
            ProjectFileAccess.boundedData(atPath: resolvedPath, maxBytes: maxReadableFileBytes).flatMap {
                String(data: $0, encoding: .utf8)
            }
        }

        guard let originalContent else {
            return .text("Error: '\(relativePath)' does not exist, is too large (over 8MB), or is not a readable text file. Use edit_file to create it.")
        }

        var oldText = oldStr
        // What's written always has the file's line endings. Otherwise a one-line `old_str`
        // with several new lines left the file with both kinds, and later edits couldn't
        // find their text.
        var newText = usesWindowsLineEndings(originalContent) && !newStr.utf8.contains(0x0D)
            ? withWindowsLineEndings(newStr)
            : newStr
        var occurrences = originalContent.components(separatedBy: oldText).count - 1

        // In a file with Windows line endings, text written with plain line breaks is never
        // found. Matching the file's endings finds it, and keeps them in what's written.
        if occurrences == 0, usesWindowsLineEndings(originalContent), oldStr.utf8.contains(0x0A), !oldStr.utf8.contains(0x0D) {
            oldText = withWindowsLineEndings(oldStr)
            newText = withWindowsLineEndings(newStr)
            occurrences = originalContent.components(separatedBy: oldText).count - 1
        }

        guard occurrences > 0 else {
            return .text("Error: 'old_str' was not found in '\(relativePath)'. Read the file again and copy the target text exactly, including whitespace and indentation. Do NOT include the line-number prefixes that read_file adds — they are not part of the file.")
        }

        guard occurrences == 1 else {
            return .text("Error: 'old_str' appears \(occurrences) times in '\(relativePath)'. Include more surrounding context so it matches exactly one location.")
        }

        let proposedContent = originalContent.replacingOccurrences(of: oldText, with: newText)

        return .pendingEdit(
            ProjectFileEditProposal(
                id: UUID(),
                path: resolvedPath,
                originalContent: originalContent,
                proposedContent: proposedContent,
                toolCallID: toolCallID,
                replacement: TextReplacement(oldText: oldText, newText: newText)
            )
        )
    }

    /// Always returns a pending proposal — whether it auto-runs or waits for the user is
    /// decided by the caller (which knows the user's "confirm terminal commands" setting).
    private static func runTerminalCommand(arguments: [String: Any], toolCallID: String) -> ToolExecutionResult {
        guard let command = arguments["command"] as? String, !command.trimmingCharacters(in: .whitespaces).isEmpty else {
            return .text("Error: 'run_terminal_command' requires a non-empty 'command' argument.")
        }

        let timeout = intArgument(arguments["timeout_seconds"]).map(TimeInterval.init)
            ?? TerminalCommandRunner.defaultTimeout

        return .pendingCommand(ProjectCommandProposal(
            id: UUID(),
            command: command,
            toolCallID: toolCallID,
            timeout: min(max(timeout, 1), TerminalCommandRunner.maximumTimeout),
            riskReason: CommandPolicy.riskReason(for: command),
            runsInBackground: arguments["run_in_background"] as? Bool ?? false
        ))
    }

    // MARK: - Live-preview support

    /// Best-effort extraction of a growing string value from a JSON object that is still
    /// being streamed and therefore not yet valid JSON. Used only to show a live preview
    /// while a tool call's arguments are still arriving — the final values always come
    /// from a fully-parsed JSON payload once the call is complete.
    static func partialStringValue(forKey key: String, inPartialJSON json: String) -> String? {
        guard let keyRange = json.range(of: "\"\(key)\"") else {
            return nil
        }

        guard let colonRange = json.range(of: ":", range: keyRange.upperBound..<json.endIndex) else {
            return nil
        }

        var index = colonRange.upperBound

        while index < json.endIndex, json[index].isWhitespace {
            index = json.index(after: index)
        }

        guard index < json.endIndex, json[index] == "\"" else {
            return nil
        }

        index = json.index(after: index)

        var result = ""
        var isEscaping = false

        while index < json.endIndex {
            let character = json[index]

            if isEscaping {
                switch character {
                case "n": result.append("\n")
                case "t": result.append("\t")
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                default: result.append(character)
                }
                isEscaping = false
            } else if character == "\\" {
                isEscaping = true
            } else if character == "\"" {
                return result
            } else {
                result.append(character)
            }

            index = json.index(after: index)
        }

        // No closing quote yet — the value is still streaming; return what we have.
        return result
    }

    // MARK: - Path safety

    /// Resolves a model-supplied path against the project root and rejects anything
    /// that would escape it, whether through `../` or through a symlink that points outside.
    static func resolveSafePath(_ relativePath: String, context: ProjectAgentContext) -> String? {
        var cleaned = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let rootURL = URL(fileURLWithPath: context.rootPath, isDirectory: true).standardizedFileURL

        // The home folder is never in the project. Taken literally, this made a folder
        // named "~" inside it.
        if cleaned == "~" || cleaned.hasPrefix("~/") {
            return nil
        }

        // Models often write a leading "/" meaning "from the project root," not the
        // filesystem root — treat it that way unless it's already under the root.
        if cleaned.hasPrefix("/"), cleaned != rootURL.path, !cleaned.hasPrefix(rootURL.path + "/") {
            // But "/tmp/notes.txt" means the real /tmp: don't quietly write it into the project.
            let first = cleaned.split(separator: "/").first.map(String.init) ?? ""
            let isInProject = FileManager.default.fileExists(atPath: rootURL.appending(path: first).path)

            if !first.isEmpty, !isInProject, FileManager.default.fileExists(atPath: "/" + first) {
                return nil
            }

            cleaned.removeFirst()
        }

        let candidateURL = cleaned.isEmpty
            ? rootURL
            : URL(fileURLWithPath: cleaned, relativeTo: rootURL).standardizedFileURL

        guard isPath(candidateURL.path, inside: rootURL.path) else {
            return nil
        }

        // Compare real locations too: a symlink inside the project can point anywhere. This
        // needs folder access, because the sandbox hides links it can't read.
        let staysInside = withSecurityScope(context: context) {
            isPath(realPath(of: candidateURL), inside: rootURL.resolvingSymlinksInPath().path)
        }

        return staysInside ? candidateURL.path : nil
    }

    private static func isPath(_ path: String, inside root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// The real location of a path that may not exist yet. Only existing folders can be
    /// symlinks, so this resolves the nearest one that exists and adds the rest back.
    private static func realPath(of url: URL) -> String {
        var existing = url
        var missingComponents: [String] = []

        // `attributesOfItem` doesn't follow links, so a dangling symlink counts as existing
        // and is resolved below rather than treated as a new file.
        while existing.path != "/",
              (try? FileManager.default.attributesOfItem(atPath: existing.path)) == nil {
            missingComponents.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }

        var resolved = existing.resolvingSymlinksInPath()

        if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: existing.path) {
            resolved = URL(fileURLWithPath: destination, relativeTo: existing.deletingLastPathComponent())
                .standardizedFileURL
                .resolvingSymlinksInPath()
        }

        return missingComponents.reduce(resolved) { $0.appendingPathComponent($1) }.path
    }

    private static func withSecurityScope<T>(context: ProjectAgentContext, _ body: () -> T) -> T {
        guard let bookmarkData = context.bookmarkData else {
            return body()
        }

        var isStale = false
        guard let scopedURL = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return body()
        }

        let isAccessing = scopedURL.startAccessingSecurityScopedResource()

        defer {
            if isAccessing {
                scopedURL.stopAccessingSecurityScopedResource()
            }
        }

        return body()
    }
}
