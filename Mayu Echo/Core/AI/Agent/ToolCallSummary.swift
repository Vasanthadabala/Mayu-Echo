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

        case "str_replace", "edit_file":
            title = "Edited \(fileName)"
            activeTitle = "Editing \(fileName)…"
            requestTitle = "Edit \(fileName)"

        case "run_terminal_command":
            let command = text("command").map { Self.clipped($0, limit: 80) } ?? "a command"
            title = "Ran \(command)"
            activeTitle = "Running \(command)…"
            requestTitle = "Run \(command)"

        case ImageGeneration.toolName:
            let subject = text("prompt").map { " of “\(Self.clipped($0))”" } ?? ""

            if arguments["edit_last_image"] as? Bool == true {
                title = "Changed the picture"
                activeTitle = "Changing the picture…"
                requestTitle = "Change the picture"
            } else {
                title = "Drew a picture\(subject)"
                activeTitle = "Drawing a picture\(subject)…"
                requestTitle = "Draw a picture"
            }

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

        default:
            title = "Called \(call.name)"
            activeTitle = "Calling \(call.name)…"
            requestTitle = "Call \(call.name)"
        }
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
