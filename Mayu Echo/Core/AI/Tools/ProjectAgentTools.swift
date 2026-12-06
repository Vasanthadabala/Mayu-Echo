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

/// What an approved edit actually changed. This can differ from the proposal if the file
/// changed while it was waiting for approval.
nonisolated struct AppliedFileEdit: Sendable, Hashable {
    let path: String
    let originalContent: String?
    let newContent: String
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
                "timeout_seconds": ["type": "integer", "description": "Optional time limit. Defaults to \(Int(TerminalCommandRunner.defaultTimeout)), maximum \(Int(TerminalCommandRunner.maximumTimeout)). Raise it for slow builds or test suites. Never start a server or watcher that doesn't exit on its own."]
            ],
            "required": ["command"]
        ]
    ]

    private static let updateTodosSchema: [String: Any] = [
        "name": AgentTodoList.toolName,
        "description": "Create or update your task list, which the user sees live. Use it for work with three or more steps. Send the COMPLETE list every time, because it replaces the previous one. Keep exactly one item in_progress while you work, and mark each item completed as soon as it is done. Skip it for simple requests.",
        "parameters": [
            "type": "object",
            "properties": [
                "todos": [
                    "type": "array",
                    "description": "The full task list, in order.",
                    "items": [
                        "type": "object",
                        "properties": [
                            "content": ["type": "string", "description": "A short description of the step."],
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
        updateTodosSchema,
        strReplaceSchema,
        editFileSchema,
        runCommandSchema
    ]

    /// Tools that can't change anything. Everything else needs `.full` access, so a tool
    /// added later is off-limits to Ask and Plan until it's deliberately listed here.
    private static let readOnlyToolNames: Set<String> = [
        "read_file", "list_directory", "find_files", "search_files", AgentTodoList.toolName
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
    private static func schemas(for access: AgentToolAccess, images: Bool, web: Bool, agents: Bool) -> [[String: Any]] {
        allSchemas.filter { schema in
            (schema["name"] as? String).map { isPermitted($0, access: access) } ?? false
        } + (images ? [ImageGeneration.schema] : []) + (web ? WebAccess.schemas : [])
            // Helpers only read the project, so any mode with tools can use them.
            + (agents && access.allowsTools ? [SubAgents.schema] : [])
    }

    /// OpenAI-style function-calling schema (`{"type": "function", "function": {... "parameters": ...}}`).
    static func toolSchemas(for access: AgentToolAccess, images: Bool = false, web: Bool = false, agents: Bool = false) -> [[String: Any]] {
        schemas(for: access, images: images, web: web, agents: agents).map { schema in
            ["type": "function", "function": schema]
        }
    }

    /// Tool schema for OpenAI's Responses API (flat, with the type alongside the name).
    ///
    /// Strict mode has to be turned off. Otherwise, the API uses it when it can, which makes
    /// every optional argument required.
    static func responsesToolSchemas(for access: AgentToolAccess, images: Bool = false, web: Bool = false, agents: Bool = false) -> [[String: Any]] {
        schemas(for: access, images: images, web: web, agents: agents).map { schema in
            schema.merging(["type": "function", "strict": false]) { _, new in new }
        }
    }

    /// Anthropic-style tool schema (flat, `input_schema` instead of `parameters`).
    static func anthropicToolSchemas(for access: AgentToolAccess, images: Bool = false, web: Bool = false, agents: Bool = false) -> [[String: Any]] {
        schemas(for: access, images: images, web: web, agents: agents).map { schema in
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

        let result = executeUnbounded(
            name: name,
            argumentsJSON: argumentsJSON,
            toolCallID: toolCallID,
            context: context
        )

        // Every text result passes through one ceiling — no individual tool can overflow
        // the conversation, regardless of what it found on disk.
        let ceiling = max(1_000, maxResultCharacters)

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
        context: ProjectAgentContext
    ) -> ToolExecutionResult {
        let arguments = (try? JSONSerialization.jsonObject(
            with: Data(argumentsJSON.utf8)
        )) as? [String: Any] ?? [:]

        switch name {
        case "read_file":
            return .text(readFile(arguments: arguments, context: context))
        case "list_directory":
            return .text(listDirectory(arguments: arguments, context: context))
        case "find_files":
            return .text(findFiles(arguments: arguments, context: context))
        case "search_files":
            return .text(searchFiles(arguments: arguments, context: context))
        case "str_replace":
            return strReplace(arguments: arguments, toolCallID: toolCallID, context: context)
        case "edit_file":
            return editFile(arguments: arguments, toolCallID: toolCallID, context: context)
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
            case .applied:
                return "File written successfully."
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
        guard !restoration.hasOutsideChanges,
              resolveSafePath(restoration.path, context: context) == restoration.path else {
            return false
        }

        return withSecurityScope(context: context) {
            guard case .text(let current) = readCurrentContent(atPath: restoration.path) else {
                return false
            }

            return current == restoration.expectedContent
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
                if let targetContent = restoration.targetContent {
                    try Data(targetContent.utf8).write(to: url, options: [])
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

    private static func readFile(arguments: [String: Any], context: ProjectAgentContext) -> String {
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

            guard FileManager.default.fileExists(atPath: resolvedPath, isDirectory: &isDirectory),
                  !isDirectory.boolValue else {
                return "Error: '\(relativePath)' does not exist."
            }

            guard let data = ProjectFileAccess.boundedData(atPath: resolvedPath, maxBytes: maxReadOnlyFileBytes) else {
                return "Error: '\(relativePath)' is too large to read (over 64MB), or can't be read. Use search_files to look inside it."
            }

            guard let text = String(data: data, encoding: .utf8) else {
                return "Error: '\(relativePath)' is not a text file."
            }

            // Minified files are one huge line, so lines are no use for paging.
            if let charOffset = intArgument(arguments["char_offset"]) {
                let count = min(intArgument(arguments["char_count"]) ?? LargeFileReading.defaultCharacterCount, maxToolResultCharacters)
                return LargeFileReading.characterWindow(of: text, path: relativePath, offset: max(charOffset, 0), count: count)
            }

            if LargeFileReading.hasLongLines(text) {
                if (relativePath as NSString).pathExtension.lowercased() == "json",
                   let outline = LargeFileReading.jsonOutline(data, path: relativePath, characterLimit: maxToolResultCharacters) {
                    return outline
                }

                return LargeFileReading.characterWindow(
                    of: text,
                    path: relativePath,
                    offset: 0,
                    count: LargeFileReading.defaultCharacterCount
                ) + "\n(This file has very long lines, so it's shown by character position.)"
            }

            let lines = text.components(separatedBy: "\n")
            let totalLines = lines.count

            guard requestedOffset <= totalLines else {
                return "Error: '\(relativePath)' has only \(totalLines) lines, but offset \(requestedOffset) was requested."
            }

            let startIndex = requestedOffset - 1
            // Clamped before adding, so a huge requested limit can't overflow.
            let endIndex = startIndex + min(requestedLimit, totalLines - startIndex)
            let slice = lines[startIndex..<endIndex]

            // Number the lines so the model can reason about and cite exact locations.
            var rendered = slice.enumerated()
                .map { offset, line in "\(startIndex + offset + 1)\t\(line)" }
                .joined(separator: "\n")

            // Guard against a single pathological long-line file blowing the context.
            if rendered.count > maxToolResultCharacters {
                rendered = String(rendered.prefix(maxToolResultCharacters)) + "\n… [truncated]"
            }

            if endIndex < totalLines {
                rendered += "\n\n… \(totalLines - endIndex) more lines. Read them with offset: \(endIndex + 1)."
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
                .filter { !$0.hasPrefix(".") }
                .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

            return visible.isEmpty ? "(empty directory)" : visible.joined(separator: "\n")
        }
    }

    // MARK: - Project-wide exploration (find / search)

    /// Directories and file types skipped when walking the project, so scans stay fast and
    /// don't drown in build artifacts, dependencies, or binary blobs.
    private static let ignoredDirectoryNames: Set<String> = [
        ".git", ".build", ".swiftpm", ".vscode", "build", "DerivedData",
        "node_modules", "Pods", ".index-build", "vendor", ".next", "dist", "out"
    ]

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
            let files = projectFiles(under: rootPath)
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
                return "No files found\(nameFilter.map { $0.isEmpty ? "" : " matching '\($0)'" } ?? "")."
            }

            let capped = matches.prefix(500)
            var output = capped.joined(separator: "\n")

            if matches.count > capped.count {
                output += "\n… and \(matches.count - capped.count) more."
            }

            return output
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
            let files = projectFiles(under: rootPath)

            var resultLines: [String] = []
            var matchCount = 0
            var filesWithMatches = 0
            let matchCap = 200

            for fullPath in files {
                let ext = (fullPath as NSString).pathExtension.lowercased()

                if let extensionFilter, !extensionFilter.isEmpty, ext != extensionFilter {
                    continue
                }

                if binaryFileExtensions.contains(ext) {
                    continue
                }

                // A NUL byte near the start means it's binary, even with a text-like extension.
                guard let data = ProjectFileAccess.boundedData(atPath: fullPath, maxBytes: maxSearchableFileBytes),
                      !data.prefix(8_192).contains(0),
                      let contents = String(data: data, encoding: .utf8) else {
                    continue
                }

                // Most files don't match at all. Checking the whole file first skips splitting
                // it into lines and matching each one.
                let fileMatches: Bool
                if let regex {
                    fileMatches = regex.firstMatch(in: contents, range: NSRange(contents.startIndex..., in: contents)) != nil
                } else {
                    fileMatches = contents.range(of: query, options: .caseInsensitive) != nil
                }

                guard fileMatches else {
                    continue
                }

                let displayPath = relativeDisplayPath(fullPath, projectRoot: projectRoot)
                var fileHadMatch = false

                for (index, line) in contents.components(separatedBy: "\n").enumerated() {
                    let matched: Bool
                    if let regex {
                        let range = NSRange(line.startIndex..<line.endIndex, in: line)
                        matched = regex.firstMatch(in: line, range: range) != nil
                    } else {
                        matched = line.range(of: query, options: .caseInsensitive) != nil
                    }

                    guard matched else {
                        continue
                    }

                    // A minified file is one huge line: show each match with the text around it.
                    if line.count > LargeFileReading.longLineLength {
                        let snippets = LargeFileReading.matchSnippets(
                            in: line,
                            query: query,
                            regex: regex,
                            limit: matchCap - matchCount
                        )

                        for snippet in snippets {
                            resultLines.append("\(displayPath):\(index + 1) (char_offset \(snippet.column)): \(snippet.snippet)")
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

                if matchCount >= matchCap {
                    resultLines.append("… stopped at \(matchCap) matches. Narrow the search (add a path or file_extension) for more.")
                    break
                }
            }

            guard !resultLines.isEmpty else {
                return "No matches for '\(query)'."
            }

            let header = "\(matchCount) match\(matchCount == 1 ? "" : "es") in \(filesWithMatches) file\(filesWithMatches == 1 ? "" : "s"):\n"
            return header + resultLines.joined(separator: "\n")
        }
    }

    /// Recursively collects readable file paths under `rootPath`, skipping ignored
    /// directories and hidden files. Caller must already hold the security scope.
    private static func projectFiles(under rootPath: String) -> [String] {
        let fileManager = FileManager.default
        var results: [String] = []
        var stack = [rootPath]

        while let current = stack.popLast(), results.count < maxFilesToScan {
            guard let entries = try? fileManager.contentsOfDirectory(atPath: current) else {
                continue
            }

            for entry in entries where !entry.hasPrefix(".") {
                // Checked here too: one folder can hold far more files than the limit.
                guard results.count < maxFilesToScan else {
                    break
                }

                let fullPath = (current as NSString).appendingPathComponent(entry)
                var isDirectory: ObjCBool = false

                guard fileManager.fileExists(atPath: fullPath, isDirectory: &isDirectory) else {
                    continue
                }

                if isDirectory.boolValue {
                    if !ignoredDirectoryNames.contains(entry),
                       !ProjectFileAccess.isSymbolicLink(atPath: fullPath) {
                        stack.append(fullPath)
                    }
                } else {
                    results.append(fullPath)
                }
            }
        }

        return results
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
                proposedContent: content,
                toolCallID: toolCallID
            )
        )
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

        let occurrences = originalContent.components(separatedBy: oldStr).count - 1

        guard occurrences > 0 else {
            return .text("Error: 'old_str' was not found in '\(relativePath)'. Read the file again and copy the target text exactly, including whitespace and indentation. Do NOT include the line-number prefixes that read_file adds — they are not part of the file.")
        }

        guard occurrences == 1 else {
            return .text("Error: 'old_str' appears \(occurrences) times in '\(relativePath)'. Include more surrounding context so it matches exactly one location.")
        }

        let proposedContent = originalContent.replacingOccurrences(of: oldStr, with: newStr)

        return .pendingEdit(
            ProjectFileEditProposal(
                id: UUID(),
                path: resolvedPath,
                originalContent: originalContent,
                proposedContent: proposedContent,
                toolCallID: toolCallID,
                replacement: TextReplacement(oldText: oldStr, newText: newStr)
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
            riskReason: CommandPolicy.riskReason(for: command)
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

        // Models often write a leading "/" meaning "from the project root," not the
        // filesystem root — treat it that way unless it's already under the root.
        if cleaned.hasPrefix("/"), cleaned != rootURL.path, !cleaned.hasPrefix(rootURL.path + "/") {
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
