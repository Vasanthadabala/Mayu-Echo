import Foundation

/// Describes a tool call in a few words ("Read ChatView.swift, lines 10–80") so the
/// transcript shows what the agent did, not just that it did something.
nonisolated struct ToolCallSummary: Sendable {
    /// What happened, for a call that worked: "Ran npm test".
    let title: String
    /// What's happening, for a call that's running now: "Running npm test…".
    let activeTitle: String
    /// What was asked for, without saying whether it happened: "Run npm test". For a call
    /// that's waiting, or that was rejected, stopped, or failed.
    let requestTitle: String

    /// Parsing a call's arguments (a whole file, for an edit) on every redraw added up, and a
    /// call's arguments only change while they stream in. So summaries are kept, keyed by the
    /// call and how much of its arguments there were.
    nonisolated(unsafe) private static let cache: NSCache<NSString, Cached> = {
        let cache = NSCache<NSString, Cached>()
        cache.countLimit = 1_000
        return cache
    }()

    private final class Cached {
        let summary: ToolCallSummary

        init(_ summary: ToolCallSummary) {
            self.summary = summary
        }
    }

    init(call: ToolCallRequest) {
        let key = "\(call.id)\u{1}\(call.name)\u{1}\(call.argumentsJSON.utf8.count)" as NSString

        if let cached = Self.cache.object(forKey: key) {
            self = cached.summary
        } else {
            self = ToolCallSummary(parsing: call)
            Self.cache.setObject(Cached(self), forKey: key)
        }
    }

    private init(parsing call: ToolCallRequest) {
        let arguments = (try? JSONSerialization.jsonObject(
            with: Data(call.argumentsJSON.utf8)
        )) as? [String: Any] ?? [:]

        func text(_ key: String) -> String? {
            guard let value = (arguments[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else {
                return nil
            }

            return value
        }

        let path = text("path")
        let fileName = path.map { ($0 as NSString).lastPathComponent } ?? "a file"

        switch call.name {
        case "read_file":
            let range = Self.lineRange(arguments)
            title = "Read \(fileName)\(range)"
            activeTitle = "Reading \(fileName)\(range)…"
            requestTitle = "Read \(fileName)\(range)"

        case "list_directory":
            let folder = path ?? "the project folder"
            title = "Listed \(folder)"
            activeTitle = "Listing \(folder)…"
            requestTitle = "List \(folder)"

        case "find_files":
            let target = text("name_contains").map { "files matching “\(Self.clipped($0))”" } ?? "project files"
            title = "Found \(target)"
            activeTitle = "Finding \(target)…"
            requestTitle = "Find \(target)"

        case "search_files":
            let query = text("query").map { "“\(Self.clipped($0))”" } ?? "the project"
            let location = path.map { " in \($0)" } ?? ""
            title = "Searched for \(query)\(location)"
            activeTitle = "Searching for \(query)\(location)…"
            requestTitle = "Search for \(query)\(location)"

        case "semantic_search":
            let query = text("query").map { "“\(Self.clipped($0))”" } ?? "the project"
            title = "Searched by meaning for \(query)"
            activeTitle = "Searching by meaning for \(query)…"
            requestTitle = "Search by meaning for \(query)"

        case "str_replace", "edit_file":
            title = "Edited \(fileName)"
            activeTitle = "Editing \(fileName)…"
            requestTitle = "Edit \(fileName)"

        case "delete_file", "move_file":
            let source = call.name == "move_file" ? text("from") : path
            let action = FileMoveWording(from: source ?? "a file", to: call.name == "move_file" ? text("to") ?? "" : nil)
            let what = action.destinationName.map { "\(action.sourceName) to \($0)" } ?? action.sourceName
            title = "\(action.pastVerb) \(what)"
            activeTitle = "\(action.activeVerb) \(what)…"
            requestTitle = "\(action.verb) \(what)"

        case "run_terminal_command":
            let command = text("command").map { Self.clipped($0, limit: 80) } ?? "a command"
            title = "Ran \(command)"
            activeTitle = "Running \(command)…"
            requestTitle = "Run \(command)"

        case ImageGeneration.toolName:
            // The model the chat model chose, until the result says which one drew it.
            let titles = Self.pictureTitles(arguments: arguments, model: text("model"))
            title = titles.title
            activeTitle = titles.activeTitle
            requestTitle = titles.requestTitle

        case WebAccess.searchToolName:
            let query = text("query").map { "“\(Self.clipped($0))”" } ?? "the web"
            title = "Searched the web for \(query)"
            activeTitle = "Searching the web for \(query)…"
            requestTitle = "Search the web"

        case WebAccess.fetchToolName:
            let site = text("url").flatMap { URL(string: $0)?.host() } ?? "a page"
            title = "Opened \(site)"
            activeTitle = "Opening \(site)…"
            requestTitle = "Open \(site)"

        case SubAgents.toolName:
            let count = SubAgents.count(argumentsJSON: call.argumentsJSON)
            let agents = count == 0 ? "helper agents" : count == 1 ? "1 helper agent" : "\(count) helper agents"
            title = "Ran \(agents)"
            activeTitle = "Running \(agents)…"
            requestTitle = "Run \(agents)"

        case AgentTodoList.toolName:
            title = "Updated the task list"
            activeTitle = "Updating the task list…"
            requestTitle = "Update the task list"

        case DocumentTools.toolName:
            let format = (text("format").flatMap(DocumentTools.Format.init(name:)) ?? .pdf)
            let name = DocumentTools.fileName(for: text("title") ?? "Document", format: format)
            title = "Created \(name)"
            activeTitle = "Creating \(name)…"
            requestTitle = "Create \(name)"

        case UserQuestions.toolName:
            let question = UserQuestions.parse(argumentsJSON: call.argumentsJSON)?.text ?? "a question"
            title = "Asked: \(Self.clipped(question, limit: 80))"
            activeTitle = "Asking a question…"
            requestTitle = "Ask: \(Self.clipped(question, limit: 80))"

        default:
            // An MCP server's tool: `mcp__github__create_issue` is "create issue" on github.
            if ExternalToolSpec.isExternal(call.name) {
                let parts = call.name.dropFirst(ExternalToolSpec.namePrefix.count).components(separatedBy: "__")
                let server = parts.first ?? "server"
                let tool = parts.dropFirst().joined(separator: "__").replacingOccurrences(of: "_", with: " ")
                title = "Used \(tool) on \(server)"
                activeTitle = "Using \(tool) on \(server)…"
                requestTitle = "Use \(tool) on \(server)"
            } else {
                title = "Called \(call.name)"
                activeTitle = "Calling \(call.name)…"
                requestTitle = "Call \(call.name)"
            }
        }
    }

    /// "Drew a picture with Gemini 3 Pro Image of “…”", naming the image model if it's known.
    static func pictureTitles(arguments: [String: Any], model: String?) -> (title: String, activeTitle: String, requestTitle: String) {
        let prompt = (arguments["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = prompt.flatMap { $0.isEmpty ? nil : " of “\(clipped($0))”" } ?? ""
        let with = model.map { " with \(ImageGeneration.displayName(of: $0))" } ?? ""

        if arguments["edit_last_image"] as? Bool == true {
            return ("Changed the picture\(with)", "Changing the picture\(with)…", "Change the picture")
        }

        return ("Drew a picture\(with)\(subject)", "Drawing a picture\(with)\(subject)…", "Draw a picture")
    }

    /// A running `run_agents` step, counting only the helpers that haven't reported yet. Nil
    /// for other steps, or when the count isn't known.
    static func workingHelpersTitle(call: ToolCallRequest, working: Int?) -> String? {
        guard call.name == SubAgents.toolName, let working else {
            return nil
        }

        switch working {
        case 0: return "Reading the helper agents’ reports"
        case 1: return "Running 1 helper agent"
        default: return "Running \(working) helper agents"
        }
    }

    /// The finished title of a drawing step, naming the model that really drew it.
    static func drawnTitle(call: ToolCallRequest, result: LLMMessage?) -> String? {
        guard call.name == ImageGeneration.toolName,
              let model = result.flatMap({ ImageGeneration.model(inResult: $0.content) }) else {
            return nil
        }

        let arguments = (try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8))) as? [String: Any] ?? [:]
        return pictureTitles(arguments: arguments, model: model).title
    }

    private static func lineRange(_ arguments: [String: Any]) -> String {
        func number(_ key: String) -> Int? {
            (arguments[key] as? Int) ?? (arguments[key] as? String).flatMap(Int.init)
        }

        switch (number("offset"), number("limit")) {
        case (let offset?, let limit?) where offset > 0 && limit > 0 && limit < 1_000_000:
            return ", lines \(offset)–\(offset + limit - 1)"
        case (let offset?, _) where offset > 1:
            return ", from line \(offset)"
        default:
            return ""
        }
    }

    private static func clipped(_ text: String, limit: Int = 48) -> String {
        let singleLine = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return singleLine.count > limit ? singleLine.prefix(limit) + "…" : singleLine
    }
}

/// How a delete or move is put into words, so its approval card and its step in the
/// conversation say the same thing: "Delete Foo.swift", "Rename a.swift to b.swift",
/// "Move a.swift to Sources/a.swift".
nonisolated struct FileMoveWording: Sendable {
    let verb: String
    let pastVerb: String
    let activeVerb: String
    let systemImage: String
    /// The file's name, without its folder.
    let sourceName: String
    /// Where it goes: the new name alone if the folder stays the same, or the whole path as
    /// it was given. Nil for a delete, or while the path hasn't arrived yet.
    let destinationName: String?

    /// - Parameter to: Where the file goes, or nil to delete it.
    init(from: String, to: String?) {
        func folder(_ path: String) -> String {
            ((path as NSString).standardizingPath as NSString).deletingLastPathComponent
        }

        sourceName = (from as NSString).lastPathComponent

        guard let to else {
            verb = "Delete"
            pastVerb = "Deleted"
            activeVerb = "Deleting"
            systemImage = "trash"
            destinationName = nil
            return
        }

        systemImage = "arrowshape.turn.up.right"

        if !to.isEmpty, folder(from) == folder(to) {
            verb = "Rename"
            pastVerb = "Renamed"
            activeVerb = "Renaming"
            destinationName = (to as NSString).lastPathComponent
        } else {
            verb = "Move"
            pastVerb = "Moved"
            activeVerb = "Moving"
            destinationName = to.isEmpty ? nil : to
        }
    }
}
