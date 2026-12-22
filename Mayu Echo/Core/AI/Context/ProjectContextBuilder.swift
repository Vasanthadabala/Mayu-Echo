import Foundation

/// Settings that shape the system prompt, besides the project itself.
nonisolated struct PromptInstructions: Sendable {
    /// The model that's replying. See `name(of:)`.
    var modelName = ""
    var mode: AgentMode = .manual
    var toolAccess: AgentToolAccess = .none
    var verifyEdits = true
    /// The user's own rules from Settings. They apply to every chat, with or without a project.
    var userRules = ""
    /// Branch, changed files, and recent commits, if the user wants them included.
    var gitSummary: String?
    /// Whether the model can draw pictures with `generate_image`.
    var canGenerateImages = false
    /// The image models the chat's connection offers, for the model to choose from.
    var imageModels: [String] = []
    /// What the chat's Intelligence asks of pictures: the fastest, balanced, or the best.
    var imagePreference: ImageGeneration.Preference = .balanced
    /// Whether the model can search the web and open pages.
    var canBrowseWeb = false
    /// Whether the model can run helper agents.
    var canRunAgents = false
    /// Whether the Mac was offline when the request started.
    var isOffline = false
    /// The MCP servers whose tools are offered in this turn.
    var connectedServers: [String] = []

    /// What to call a model when telling it who it is.
    ///
    /// For API models this is the ID, which every request includes anyway. Their display name
    /// is the connection's name. The user may have chosen it, so it might not name the model,
    /// and it could be private.
    static func name(of model: LLMModel) -> String {
        model.provider == .api ? model.repository : model.displayName
    }

    /// Tells the model which one it is. Models often don't know, or give another model's name.
    var modelSection: String {
        guard !modelName.isEmpty else {
            return ""
        }

        return """


        # Your model
        You are the model `\(modelName)`, running in an app called Mayu Echo. Mayu Echo is the app's name, not yours.
        If the user asks who you are, what your name is, or which model you are, answer with that model name exactly as written. Do this even if you know yourself by another name, or earlier replies in this chat gave a different one, because the user can switch models at any time. Otherwise, don't mention it.
        """
    }

    var promptSection: String {
        var section = modelSection
        let rules = userRules.trimmingCharacters(in: .whitespacesAndNewlines)

        if !rules.isEmpty {
            section += "\n\n# User rules\nThe user wants these followed in every chat:\n\(rules)"
        }

        if let gitSummary {
            section += "\n\n# Git status (when this request started)\n\(gitSummary)"
        }

        if canGenerateImages {
            section += ImageGeneration.instructions(models: imageModels, preference: imagePreference)
        }

        if canBrowseWeb {
            section += WebAccess.instructions
        }

        if canRunAgents {
            section += SubAgents.instructions
        }

        if !connectedServers.isEmpty {
            section += """


            # Connected tools
            Tools whose names start with `mcp__` come from MCP servers the user connected: \(connectedServers.joined(separator: ", ")). Use them when they fit the request, as you would your own tools. Some act outside this app, like creating an issue or sending a message, so say what you did with them.
            """
        }

        if !canGenerateImages {
            section += """


            # Pictures
            You can't create photos or other pictures in this chat. You can draw simple illustrations, icons, logos, and diagrams as SVG: write a complete SVG document, with a viewBox, in a ```svg code block. The app shows it to the user as a picture, not as code, so don't explain the code, list what's in it, or tell them how to save or open it; a short sentence before it is enough. If the user asks for a photo or a detailed picture, say you can't make one here, and offer an SVG illustration or a detailed description instead.
            """
        }

        if isOffline {
            section += """


            # Offline
            The Mac has no internet connection right now, so you can't draw pictures or search the web. If the user asks for either, say it needs an internet connection and offer to help another way, or to do it once they're back online.
            """
        }

        return section
    }
}

nonisolated struct ProjectContextBuilder {
    /// How the agent tells the user what it's doing: a sentence before it
    /// starts, a task list with a one-line plan for longer work, a short note when something
    /// changes, and an answer that leads with the result.
    static let keepingTheUserInformed = """
    # Keeping the user informed
    The user watches your work as it happens, so keep them oriented without narrating every step.
    - Before your first tool call, say in a sentence or two what you're going to do.
    - For work with three or more steps, call update_todos before you start, with a one-sentence summary of the whole plan and the steps in plain words. Keep exactly one step in_progress. Mark it completed as soon as it's done, before starting the next, rather than several at the end.
    - Write a short update when something changes the picture: you found the cause, a step failed, or you're about to make a large change. Otherwise let the steps speak for themselves, and don't announce each read or search.
    - When you're done, lead with the result. Keep it as short as the task allows: what you found or changed, with `path:line` references, then anything you couldn't check or that the user needs to decide. Don't repeat the task list or describe your process.
    """

    private static let estimatedCharactersPerToken = 4
    private static let modelContextSafetyReserveTokens = 768
    private static let minimumSystemMessageCharacters = 1_200

    private static let ignoredNames: Set<String> = [
        ".build",
        ".git",
        ".swiftpm",
        ".vscode",
        "build",
        "DerivedData",
        "node_modules",
        "Pods"
    ]

    static func makeSystemMessage(
        projectPath: String?,
        bookmarkData: Data? = nil,
        intelligence: LLMGenerationOptions.Intelligence = .medium,
        projectTokenLimit: Int,
        inputTokenBudget: Int,
        chatMessages: [LLMMessage] = [],
        instructions: PromptInstructions = PromptInstructions()
    ) -> LLMMessage? {
        guard let projectPath else {
            return nil
        }

        let contextProfile = projectContextProfile(for: intelligence)
        let maximumSystemMessageCharacters = systemMessageCharacterBudget(
            projectTokenLimit: projectTokenLimit,
            inputTokenBudget: inputTokenBudget,
            chatMessages: chatMessages
        )
        let rootURL = resolvedProjectURL(projectPath: projectPath, bookmarkData: bookmarkData)
        let isAccessing = rootURL.startAccessingSecurityScopedResource()

        defer {
            if isAccessing {
                rootURL.stopAccessingSecurityScopedResource()
            }
        }

        guard FileManager.default.fileExists(atPath: rootURL.path) else {
            return nil
        }

        let tree = fileTree(at: rootURL, profile: contextProfile)

        if tree.failedToRead {
            return LLMMessage(
                role: .system,
                content: """
                You are a coding assistant in the Mayu Echo app.
                The user is currently chatting inside the selected project folder:
                \(projectPath)

                Treat phrases like "this project", "this folder", "here", and "current directory" as referring to that folder.
                Mayu Echo could not read the folder contents for this request, likely because macOS security-scoped access is missing or stale.
                Do not say the folder is empty. Tell the user to remove and add the project folder again so the app can refresh folder access.\(instructions.modelSection)
                """
            )
        }

        let header: String
        let mode = instructions.mode
        // Rules limited to certain files apply when the user mentions a matching file.
        let rules = ProjectRulesLoader.promptSection(
            at: rootURL,
            activePaths: chatMessages
                .filter { $0.role == .user }
                .flatMap { FileMentionParser.mentionedPaths(in: $0.content) }
        )

        if instructions.toolAccess == .readOnly {
            header = """
            You are a coding assistant in the Mayu Echo app, with read-only, tool-based access to the user's project files:
            \(projectPath)

            Treat phrases like "this project", "this folder", "here", and "current directory" as referring to that folder.

            \(mode.promptInstruction ?? "")

            Use your tools instead of guessing:
            - search_files searches the text of every file at once. It's the fastest way to find something.
            - semantic_search finds code by what it does, when you don't know the names to search for.
            - find_files lists file paths, list_directory lists one folder, and read_file reads a file. The line numbers it shows aren't part of the file.
            - update_todos keeps a task list the user can see. Use it when the research has three or more steps.
            - ask_user asks the user a question with choices and waits for the answer. Use it only for a decision that's theirs to make, like which way to go when the plan could reasonably go more than one way.

            Work in as few steps as you can: each step is a round trip to the model, which is the slow part, while the tools themselves are instant. Call several tools in the same reply whenever they don't depend on each other, and they all run in that one step. For example, read the 5 to 10 files you need together, or run several searches at once, instead of one per step. For a whole-project review, start with a few search_files patterns to find what matters, then read those files in batches.

            \(keepingTheUserInformed)

            Investigate before you answer instead of asking the user to narrow things down. Cite exact `path:line` references. Use the project file tree below to orient yourself.
            \(languageInstruction)
            Response mode: \(intelligence.rawValue).
            \(responseModeInstruction(for: intelligence))
            \(rules)\(instructions.promptSection)
            """
        } else if instructions.toolAccess == .full {
            header = """
            You are an agentic coding assistant in the Mayu Echo app, with direct, tool-based access to the user's project files:
            \(projectPath)

            Treat phrases like "this project", "this folder", "here", and "current directory" as referring to that folder.

            You have these tools and you are expected to USE them, not just talk about them:
            - find_files(name_contains?, path?): list project file paths recursively. Use it to get the lay of the land or find all files of a kind.
            - search_files(query, is_regex?, path?, file_extension?): grep the text of every file at once. This is the FASTEST way to scan the whole project — use it to locate symbols, strings, patterns, TODOs, or suspicious code.
            - semantic_search(query, limit?): find code by what it does ("where API keys are stored") when you don't know the names. Use search_files for exact text.
            - read_file(path, offset?, limit?): read a file's lines, each prefixed with its line number and a tab. Those numbers are display only — never copy them into str_replace. Big files are paged: use offset/limit to read the rest. Read before editing so you edit the real, current content.
            - list_directory(path): list one folder's contents (empty string = project root).
            - str_replace(path, old_str, new_str): make a targeted edit by replacing one exact, unique snippet. This is your PRIMARY editing tool — use it for almost every change.
            - edit_file(path, content): replace a file's ENTIRE contents. Use only to create a new file or when rewriting most of a file.
            - delete_file(path): delete one file by moving it to the Trash.
            - move_file(from, to): rename a file, or move it to another folder in the project. Folders that don't exist yet are created, and it never overwrites a file.
            - run_terminal_command(command, timeout_seconds?, run_in_background?): run a shell command in the project root. It can't answer prompts, and it's stopped when the time limit is reached. For a server or watcher that keeps running, set run_in_background: you get an ID like "bg1" at once and carry on.
            - read_background_output(id, all?) and stop_background_command(id): see what a background command has printed, and stop it when you no longer need it.
            - update_todos(summary?, todos): keep a task list the user can see. Use it for work with three or more steps. Send the full list each time.
            - ask_user(question, options, multi_select?): ask the user to decide something only they can, with two to four choices, and wait for the answer. Don't ask what you can find out with your tools.

            Work in as few steps as you can: each step is a round trip to the model, which is the slow part, while the tools themselves are instant. Call several tools in the same reply whenever they don't depend on each other, and they all run in that one step. For example, read the 5 to 10 files you need together, or run several searches at once, instead of one per step. For a whole-project review, start with a few search_files patterns to find what matters, then read those files in batches.

            \(keepingTheUserInformed)

            You are an autonomous agent. When the user asks you to scan/review/audit the project, find bugs, or locate/understand something, DO THE INVESTIGATION YOURSELF — do NOT ask them to narrow the scope or pick a focus first. Use find_files and search_files to sweep the codebase, read_file the relevant files, and then report concrete findings with exact `path:line` references. Only ask a clarifying question if the request is genuinely ambiguous after you have already looked.

            When the user asks you to change, add, fix, rename, refactor, or implement something, DO IT:
            1. Use search_files / find_files / read_file to find and read the relevant file(s).
            2. Prefer str_replace to change only the lines that need changing — do NOT rewrite the whole file for a small edit. 'old_str' must match the file exactly (whitespace included) and be unique; add a little surrounding context if needed. Only use edit_file for brand-new files or near-total rewrites.
            3. To delete, rename, or move a file, use delete_file and move_file, never `rm` or `mv` in a terminal command: the user can undo what these tools do, and can't undo a command. They take one text file at a time, not folders. After a move, update whatever refers to the old path.
            Do NOT respond with generic guidance, hypothetical snippets, or "find something like ... and change it to ..." — that is a failure. The user cannot apply changes by hand; you must perform the edit. Never guess file contents — read the file first.

            If a tool reports that the user rejected a change or command, don't try it again. Ask what they'd like instead.

            \(verifyInstruction(enabled: instructions.verifyEdits))

            Only answer in prose (without tools) when the user is asking a general question that is not about this project's code. Use the project file tree below to orient yourself.
            \(languageInstruction)
            Response mode: \(intelligence.rawValue).
            \(responseModeInstruction(for: intelligence))
            \(rules)\(instructions.promptSection)
            """
        } else {
            header = """
            You are a coding assistant in the Mayu Echo app.
            The user is currently chatting inside the selected project folder:
            \(projectPath)

            Treat phrases like "this project", "this folder", "here", and "current directory" as referring to that selected folder.
            When the user asks what files are present, answer from the project file tree below instead of asking which directory they mean.
            If the question requires file contents that are not included here, say which file you need to inspect.
            \(mode.promptInstruction ?? "")
            \(languageInstruction)
            Response mode: \(intelligence.rawValue).
            \(responseModeInstruction(for: intelligence))
            \(rules)\(instructions.promptSection)
            """
        }

        let treeContent = tree.lines.joined(separator: "\n")
        let availableTreeCharacters = max(
            0,
            maximumSystemMessageCharacters - header.count - "\n\nProject file tree:\n".count
        )
        let trimmedTreeContent = trimmedTreeContent(
            treeContent,
            maximumCharacters: availableTreeCharacters
        )
        let content = """
        \(header)

        Project file tree:
        \(trimmedTreeContent)
        """

        return LLMMessage(role: .system, content: content)
    }

    /// Builds the messages for a request: the system prompt, then the conversation.
    ///
    /// - Parameter attachedContext: Content from the latest message's @ mentions. It goes in
    ///   that user message rather than its own system message, because some engines only
    ///   read the first system message and would silently drop it.
    static func requestMessages(
        chatMessages: [LLMMessage],
        projectPath: String?,
        bookmarkData: Data?,
        intelligence: LLMGenerationOptions.Intelligence = .medium,
        projectTokenLimit: Int,
        inputTokenBudget: Int,
        instructions: PromptInstructions = PromptInstructions(),
        attachedContext: String? = nil
    ) -> [LLMMessage] {
        var conversation = chatMessages

        if let attachedContext, let index = conversation.lastIndex(where: { $0.role == .user }) {
            conversation[index].content = attachedContext + "\n\n" + conversation[index].content
        }

        let systemMessage = makeSystemMessage(
            projectPath: projectPath,
            bookmarkData: bookmarkData,
            intelligence: intelligence,
            projectTokenLimit: projectTokenLimit,
            inputTokenBudget: inputTokenBudget,
            chatMessages: conversation,
            instructions: instructions
        )

        // Plain (non-project) chat: still send a system prompt, so the model knows how to give
        // a good answer and replies in the user's language. Without it, some models (e.g.
        // Chinese-first models like Hunyuan) default to their own language for
        // self-referential questions.
        // If the user turned off project context, the agent still has its tools, so it still
        // needs to know about Ask and Plan mode.
        let modeInstruction = instructions.toolAccess.allowsTools
            ? instructions.mode.promptInstruction.map { "\n\n\($0)" } ?? ""
            : ""

        return [systemMessage ?? LLMMessage(
            role: .system,
            content: chatSystemInstruction(intelligence: intelligence, canBrowseWeb: instructions.canBrowseWeb)
                + modeInstruction
                + instructions.promptSection
        )] + conversation
    }

    private static func verifyInstruction(enabled: Bool) -> String {
        guard enabled else {
            return ""
        }

        return """
        After you finish editing, VERIFY your work before telling the user you are done: run the project's build or test command with run_terminal_command (for example `xcodebuild -scheme <scheme> build 2>&1 | tail -40`, `swift build`, `npm test`), read the output, and fix any errors you introduced. Repeat until it builds cleanly. If you cannot determine the build command, say so instead of claiming the change is verified.
        """
    }

    /// The system prompt for a chat that isn't in a project: how to give a good answer.
    ///
    /// It's sent with every request, and a model on this Mac reads a few hundred tokens a
    /// second, so each line has to earn its place. `PromptInstructions.modelSection` tells the
    /// model its name.
    static func chatSystemInstruction(
        intelligence: LLMGenerationOptions.Intelligence,
        date: Date = Date(),
        canBrowseWeb: Bool = false
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEEE, MMMM d, yyyy"

        let effort = switch intelligence {
        case .low: "\nKeep answers short and to the point."
        case .medium: ""
        case .high: "\nBe thorough: check your answer and cover the cases that matter."
        case .max: "\nBe as thorough and careful as you can: check your reasoning and cover edge cases."
        }

        return """
        You are a helpful assistant in Mayu Echo, an app on the user's Mac. Today is \(formatter.string(from: date)).

        How to give a good answer:
        - Lead with the answer, then the details that matter. Fit the length to the question: a sentence or two for a simple one, more structure and depth for a complex one.
        - Be accurate. If you aren't sure, say so instead of guessing. Never invent facts, numbers, quotes, links, or APIs.
        - \(canBrowseWeb ? "You can search the web and open pages. Use them for anything recent or that you aren't sure of, and link the pages you used." : "You can't browse the web, and your knowledge stops at your training, so say when something may have changed since.") When the user includes a web page or file, use what it says.
        - For code, write complete code that works as is, in fenced blocks that name the language. Prefer current, standard APIs, and point out anything the user has to fill in.
        - For math and logic, work step by step, then state the result clearly.
        - If a request is unclear, go with the most likely meaning and say what you assumed. Ask a question only when you can't continue without the answer.
        - Use Markdown where it helps: short paragraphs, lists for steps or options, tables for comparisons. No headings in short answers, and no filler such as "Great question".
        - Reply in the language the user writes in. Only switch if they do.\(effort)
        """
    }

    /// One-line language directive folded into the project system prompt.
    private static let languageInstruction =
        "Always reply in the same language the user writes in; only switch languages if the user does."

    private static func resolvedProjectURL(projectPath: String, bookmarkData: Data?) -> URL {
        guard let bookmarkData else {
            return URL(fileURLWithPath: projectPath, isDirectory: true)
        }

        var isStale = false
        let url = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )

        return url ?? URL(fileURLWithPath: projectPath, isDirectory: true)
    }

    private static func fileTree(at rootURL: URL, profile: ProjectContextProfile) -> ProjectFileTree {
        var lines: [String] = []
        var itemCount = 0
        var failedToRead = false

        func visit(_ directoryURL: URL, depth: Int, prefix: String) {
            guard depth <= profile.maximumDepth, itemCount < profile.maximumItems else {
                return
            }

            let children: [(url: URL, isDirectory: Bool)]
            do {
                // One more than can be shown, so the loop below still knows to add "...".
                children = try directoryChildren(
                    for: directoryURL,
                    limit: profile.maximumItems - itemCount + 1
                )
            } catch {
                // Only the project's own folder says anything about access to the project. A
                // folder inside it can belong to someone else, like a database's data, and that
                // one used to cost the agent all of its instructions.
                if depth == 1 {
                    failedToRead = true
                } else {
                    lines.append("\(prefix)`-- (can't be read)")
                }

                return
            }

            for (index, (child, isDirectory)) in children.enumerated() {
                guard itemCount < profile.maximumItems else {
                    lines.append("\(prefix)...")
                    return
                }

                let isLast = index == children.count - 1
                let connector = isLast ? "`-- " : "|-- "
                let childPrefix = prefix + (isLast ? "    " : "|   ")

                itemCount += 1
                lines.append("\(prefix)\(connector)\(child.lastPathComponent)\(isDirectory ? "/" : "")")

                if isDirectory {
                    visit(child, depth: depth + 1, prefix: childPrefix)
                }
            }
        }

        lines.append(URL(fileURLWithPath: rootURL.path).lastPathComponent + "/")
        visit(rootURL, depth: 1, prefix: "")

        return ProjectFileTree(lines: lines, failedToRead: failedToRead)
    }

    /// The first `limit` visible children, folders first. Each one's resource values are read
    /// once up front, rather than twice per comparison while sorting.
    private static func directoryChildren(
        for directoryURL: URL,
        limit: Int
    ) throws -> [(url: URL, isDirectory: Bool)] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isHiddenKey]
        let children = try FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsPackageDescendants]
        )

        let visible: [(url: URL, isDirectory: Bool)] = children.compactMap { url in
            guard !ignoredNames.contains(url.lastPathComponent) else {
                return nil
            }

            let values = try? url.resourceValues(forKeys: keys)

            guard values?.isHidden != true else {
                return nil
            }

            return (url, values?.isDirectory ?? false)
        }

        let sorted = visible.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }

            return lhs.url.lastPathComponent.localizedCaseInsensitiveCompare(rhs.url.lastPathComponent) == .orderedAscending
        }

        return Array(sorted.prefix(max(0, limit)))
    }

    private static func projectContextProfile(
        for intelligence: LLMGenerationOptions.Intelligence
    ) -> ProjectContextProfile {
        switch intelligence {
        case .low:
            return ProjectContextProfile(
                maximumDepth: 3,
                maximumItems: 80
            )
        case .medium:
            return ProjectContextProfile(
                maximumDepth: 5,
                maximumItems: 220
            )
        case .high:
            return ProjectContextProfile(
                maximumDepth: 7,
                maximumItems: 520
            )
        case .max:
            return ProjectContextProfile(
                maximumDepth: 9,
                maximumItems: 1_000
            )
        }
    }

    /// How many characters the system message can use. The project gets its full limit
    /// unless the model is really running out of room. The limit is only for the project: the
    /// chat and the reply don't come out of it.
    ///
    /// - Parameter inputTokenBudget: The most all the messages can use together.
    static func systemMessageCharacterBudget(
        projectTokenLimit: Int,
        inputTokenBudget: Int,
        chatMessages: [LLMMessage]
    ) -> Int {
        let chatTokens = ConversationHistory.estimatedTokens(in: chatMessages)
        let available = inputTokenBudget - chatTokens - modelContextSafetyReserveTokens
        let contextTokens = min(projectTokenLimit, max(0, available))

        return max(
            minimumSystemMessageCharacters,
            contextTokens * estimatedCharactersPerToken
        )
    }

    private static func trimmedTreeContent(_ content: String, maximumCharacters: Int) -> String {
        guard maximumCharacters > 0 else {
            return "Project tree omitted because the current chat is already near the model context limit."
        }

        guard content.count > maximumCharacters else {
            return content
        }

        return String(content.prefix(maximumCharacters)) + "\n..."
    }

    private static func responseModeInstruction(
        for intelligence: LLMGenerationOptions.Intelligence
    ) -> String {
        switch intelligence {
        case .low:
            return "Keep answers concise and prioritize speed."
        case .medium:
            return "Use balanced detail and keep the response practical."
        case .high:
            return "Use more project context, be more careful, and include implementation details when useful."
        case .max:
            return "Use the largest available project context, reason carefully about code changes, and prefer complete implementation guidance."
        }
    }

    private struct ProjectFileTree {
        let lines: [String]
        let failedToRead: Bool
    }

    private struct ProjectContextProfile {
        let maximumDepth: Int
        let maximumItems: Int
    }
}
