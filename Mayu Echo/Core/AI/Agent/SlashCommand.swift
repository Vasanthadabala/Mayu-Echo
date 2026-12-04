import Foundation

/// A `/command` the user can run from the composer.
nonisolated struct SlashCommand: Identifiable, Hashable, Sendable {
    enum Behavior: Hashable, Sendable {
        /// Sends instructions to the model.
        case prompt(String)
        /// Switches mode, then sends whatever follows the command.
        case mode(AgentMode)
        /// Runs a shell command typed by the user.
        case terminal
        /// Summarizes the conversation to free up context.
        case compact
        /// Deletes every message in the chat.
        case clear
    }

    let name: String
    let summary: String
    let behavior: Behavior
    /// The project file a custom command came from, or nil for a built-in one.
    var sourcePath: String?

    var id: String { name }

    var systemImage: String {
        guard sourcePath == nil else {
            return "text.document"
        }

        switch behavior {
        case .mode(let mode): return mode.iconName
        case .terminal: return "terminal"
        case .compact: return "arrow.down.right.and.arrow.up.left"
        case .clear: return "trash"
        case .prompt: break
        }

        switch name {
        case "review": return "plus.forwardslash.minus"
        case "fix": return "ladybug"
        case "explain": return "lightbulb"
        case "test": return "checkmark.seal"
        default: return "text.document"
        }
    }

    /// Whether the command does something useful with no text after it. If not, choosing it
    /// in the menu should wait for the user to type the rest.
    var runsWithoutArguments: Bool {
        switch behavior {
        case .terminal: return false
        case .prompt, .mode, .compact, .clear: return true
        }
    }
}

nonisolated enum SlashCommandCatalog {
    /// A typed message matched to its command.
    struct Invocation: Equatable, Sendable {
        let command: SlashCommand
        let arguments: String
    }

    static let builtIns: [SlashCommand] = [
        SlashCommand(name: "plan", summary: "Plan a change before building it", behavior: .mode(.plan)),
        SlashCommand(name: "ask", summary: "Ask a question without changing anything", behavior: .mode(.ask)),
        SlashCommand(name: "agent", summary: "Make changes, with your approval", behavior: .mode(.manual)),
        SlashCommand(
            name: "review",
            summary: "Review uncommitted changes for bugs",
            behavior: .prompt("""
            Review the uncommitted changes in this project (`git diff HEAD`, plus any untracked files). If you can't run git, find the changed files another way or ask me for them.
            Read enough of the surrounding code to understand each change. Look for bugs, missed edge cases, security problems, and broken callers. Don't comment on style.
            List the problems from most to least serious, each with its `path:line`, how it fails, and how to fix it. If you don't find any, say so. Don't change any files.
            """)
        ),
        SlashCommand(
            name: "fix",
            summary: "Find and fix a bug or build error",
            behavior: .prompt("""
            Find the root cause of the problem below and fix it. If no problem is given, build the project or run its tests and fix what fails.
            Confirm the cause in the code before you edit. Make the smallest change that fixes the cause instead of hiding the symptom, then verify it.
            """)
        ),
        SlashCommand(
            name: "explain",
            summary: "Explain code or how something works",
            behavior: .prompt("""
            Explain the code or topic below, or this project's overall architecture if none is given.
            Read the code first. Start with a short overview, then follow the main flow and cite `path:line` for the important parts. Don't change any files.
            """)
        ),
        SlashCommand(
            name: "test",
            summary: "Write tests",
            behavior: .prompt("""
            Write tests for the code below, or for the uncommitted changes if none is given.
            Use this project's existing test framework and conventions. Cover normal behavior, edge cases, and failures. Run the tests. If one fails because the code is wrong, tell me instead of changing the test to match.
            """)
        ),
        SlashCommand(
            name: "init",
            summary: "Create AGENTS.md instructions for this project",
            behavior: .prompt("""
            Create an AGENTS.md at the project root with instructions for AI coding agents. If one exists, improve it and keep what's still correct.
            Look through the project first. Cover how to build, run, and test it, how the code is organized, and any conventions that aren't obvious. Include only what you've confirmed in the project, and keep it under 60 lines.
            """)
        ),
        SlashCommand(name: "terminal", summary: "Run a shell command yourself", behavior: .terminal),
        SlashCommand(name: "compact", summary: "Summarize the chat to free up context", behavior: .compact),
        SlashCommand(name: "clear", summary: "Delete every message in this chat", behavior: .clear)
    ]

    /// Where projects keep custom commands. The first folder wins if two share a name.
    private static let commandDirectories = [".mayu/commands", ".cursor/commands", ".claude/commands"]
    private static let maximumCustomCommands = 100

    /// Built-in commands plus the project's own. Custom commands can't replace built-in ones,
    /// so opening an unfamiliar project never changes what a familiar command does.
    static func commands(projectPath: String?, bookmarkData: Data?) -> [SlashCommand] {
        guard let projectPath else {
            return builtIns
        }

        let custom = ProjectFileAccess.withSecurityScope(bookmarkData: bookmarkData) {
            customCommands(projectPath: projectPath)
        }

        return merged(custom: custom)
    }

    static func merged(custom: [SlashCommand]) -> [SlashCommand] {
        var seen = Set(builtIns.map(\.name) + ["term"])
        return builtIns + custom.filter { seen.insert($0.name).inserted }
    }

    /// Matches a typed message to a command. Returns nil for anything else, including paths
    /// like `/usr/bin`, so those are sent as ordinary text.
    static func invocation(for text: String, commands: [SlashCommand]) -> Invocation? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        guard trimmed.hasPrefix("/") else {
            return nil
        }

        let body = trimmed.dropFirst()
        let nameEnd = body.firstIndex(where: \.isWhitespace) ?? body.endIndex
        var name = body[..<nameEnd].lowercased()

        if name == "term" {
            name = "terminal"
        }

        guard let command = commands.first(where: { $0.name == name }) else {
            return nil
        }

        return Invocation(
            command: command,
            arguments: body[nameEnd...].trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// Adds the user's text to a prompt: in place of `$ARGUMENTS` if it's there, otherwise at
    /// the end.
    static func expand(_ template: String, arguments: String) -> String {
        if template.contains("$ARGUMENTS") {
            return template.replacingOccurrences(of: "$ARGUMENTS", with: arguments)
        }

        return arguments.isEmpty ? template : "\(template)\n\n\(arguments)"
    }

    /// What's been typed after "/" while the user is still choosing a command. Returns nil
    /// once they've typed a space, or if the message doesn't start with "/".
    static func activeQuery(in text: String) -> String? {
        guard text.hasPrefix("/") else {
            return nil
        }

        let query = text.dropFirst()
        return query.contains(where: { $0.isWhitespace || $0 == "/" }) ? nil : String(query)
    }

    static func suggestions(for query: String, in commands: [SlashCommand]) -> [SlashCommand] {
        commands
            .enumerated()
            .compactMap { index, command in
                FuzzyMatcher.score(name: command.name, path: command.name, query: query)
                    .map { (command: command, score: $0, index: index) }
            }
            .sorted { ($0.score, $0.index) < ($1.score, $1.index) }
            .map(\.command)
    }

    static func customCommand(name: String, text: String, sourcePath: String) -> SlashCommand? {
        let rule = ProjectRule.parse(name: name, text: text)

        guard !rule.body.isEmpty else {
            return nil
        }

        // Without a description, use the first line of the prompt.
        let firstLine = rule.body
            .split(whereSeparator: \.isNewline)
            .first
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# ")) } ?? ""

        return SlashCommand(
            name: name,
            summary: rule.description ?? (firstLine.count > 80 ? firstLine.prefix(80) + "…" : firstLine),
            behavior: .prompt(rule.body),
            sourcePath: sourcePath
        )
    }

    private static func customCommands(projectPath: String) -> [SlashCommand] {
        commandDirectories.flatMap { directory -> [SlashCommand] in
            let directoryPath = (projectPath as NSString).appendingPathComponent(directory)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directoryPath)) ?? []

            return names
                .filter { ($0 as NSString).pathExtension.lowercased() == "md" }
                .sorted()
                .prefix(maximumCustomCommands)
                .compactMap { fileName in
                    let path = (directoryPath as NSString).appendingPathComponent(fileName)

                    guard let text = FileManager.default.contents(atPath: path)
                        .flatMap({ String(data: $0, encoding: .utf8) }) else {
                        return nil
                    }

                    // Command names can't contain spaces, so "Fix Lint.md" becomes /fix-lint.
                    let name = (fileName as NSString).deletingPathExtension
                        .lowercased()
                        .split(whereSeparator: \.isWhitespace)
                        .joined(separator: "-")

                    return customCommand(name: name, text: text, sourcePath: "\(directory)/\(fileName)")
                }
        }
    }
}
