import Foundation

/// Helper agents. For a big job that splits into independent
/// parts, such as auditing different areas of the code, the agent hands each part to a helper.
/// The helpers run at the same time, each with its own fresh context and read-only tools, and
/// send back short reports, which the agent combines. One agent alone has to do every step one
/// after another, with its conversation growing all the way.
nonisolated enum SubAgents {
    static let toolName = "run_agents"
    /// More would mostly hit the provider's limit on requests at once.
    static let maximumAgents = 6
    /// Steps each helper can take before it has to report.
    static let maximumSteps = 40
    /// Longest report passed back from one helper, in characters.
    static let maximumReportLength = 8_000

    struct Assignment: Equatable, Sendable {
        /// A few words, shown to the user.
        let title: String
        /// Everything the helper needs to know, since it sees nothing else.
        let task: String
    }

    struct Report: Equatable, Sendable {
        enum Status: String, Equatable, Sendable {
            case done
            case failed
            case stopped
        }

        let title: String
        let status: Status
        let text: String
        let duration: TimeInterval
        let steps: Int
    }

    /// Where a helper had got to when it was cut short: its conversation so far, with
    /// everything it read. With this it carries on from there instead of starting again.
    struct Checkpoint: Sendable {
        let messages: [LLMMessage]
        let steps: Int
    }

    /// How a helper ended.
    struct Outcome: Sendable {
        let report: Report
        /// Set when it didn't finish and has something to carry on from.
        var checkpoint: Checkpoint?
        /// Set when it stopped because nothing got through for minutes (see
        /// `NetworkRetry.patience`). The agent that started it would only run into the same
        /// trouble, so the whole turn stops there.
        var stalled: String?
    }

    /// How a helper is told apart when it's run again: by its title, whatever the case or
    /// spacing.
    static func key(for title: String) -> String {
        title.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The conversation as far as it's whole. A helper can be cut short between running the
    /// tools of one step, which leaves calls without results. Those are dropped, and the
    /// step is asked for again.
    static func resumable(_ messages: [LLMMessage]) -> [LLMMessage] {
        guard let index = messages.lastIndex(where: { $0.role == .assistant }),
              let calls = messages[index].toolCalls, !calls.isEmpty else {
            return messages
        }

        let answered = Set(messages[index...].compactMap(\.toolCallID))
        return calls.allSatisfy { answered.contains($0.id) } ? messages : Array(messages[..<index])
    }

    // MARK: - The tool

    static let schema: [String: Any] = [
        "name": toolName,
        "description": "Run up to \(maximumAgents) helper agents at the same time, each on its own part of a big job, then get their reports back. Each helper starts fresh, can only read the project (read, list, find, search), and works alone. Use it when a task spans many files and splits into independent parts, like auditing different areas of the code or checking several kinds of problems. It's much faster than doing every step yourself. Don't use it for small tasks or for changes.",
        "parameters": [
            "type": "object",
            "properties": [
                "agents": [
                    "type": "array",
                    "description": "One entry per helper, at most \(maximumAgents). Split the work so they don't overlap.",
                    "items": [
                        "type": "object",
                        "properties": [
                            "title": ["type": "string", "description": "A few words for the user, like \"Memory leaks in Features\"."],
                            "task": ["type": "string", "description": "Complete instructions: what to look for, which folders or files to cover, and what to put in the report. The helper sees nothing else from this chat."]
                        ],
                        "required": ["title", "task"]
                    ]
                ]
            ],
            "required": ["agents"]
        ]
    ]

    /// For models that call tools in text (see `LocalToolProtocol`).
    static let textDescription = #"{"agents": [{"title": "<a few words>", "task": "<complete instructions: what to look for, where, what to report>"}]} — runs up to 6 read-only helper agents at once on independent parts of a big job, and returns their reports."#

    /// Added to the system prompt when the tool is offered.
    static let instructions = """


    # Helper agents
    You can run up to \(maximumAgents) helper agents at the same time with \(toolName). Use them for big jobs that span many files and split into independent parts: a codebase audit, a review of several areas, or checking for several kinds of problems. Give each helper a self-contained task that names the folders or files to cover and what to report, and split the work so they don't overlap. They can only read. For small tasks, or anything that needs changes, work on your own.

    In the same reply as the \(toolName) call, before it, tell the user how you've split the work: a sentence on what's being covered and how big it is (for example, "about 38k lines across 157 files"), a short numbered list with what each helper covers, and a sentence on what you'll do when they report back. Give each helper a short title that says the same, like "Bug scan: chat view model".

    When their reports come back, check the most important findings against the code yourself before you rely on them, then combine everything into one answer. Say which findings you checked.
    """

    /// The helpers asked for in a call, at most `maximumAgents`.
    static func assignments(argumentsJSON: String) -> [Assignment] {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any],
              let items = (object["agents"] ?? object["tasks"]) as? [Any] else {
            return []
        }

        let parsed = items.compactMap { item -> Assignment? in
            if let task = item as? String {
                let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : Assignment(title: shortTitle(trimmed), task: trimmed)
            }

            guard let fields = item as? [String: Any],
                  let task = (fields["task"] ?? fields["prompt"] ?? fields["instructions"]) as? String else {
                return nil
            }

            let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)

            guard !trimmed.isEmpty else {
                return nil
            }

            let title = ((fields["title"] ?? fields["name"]) as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)

            return Assignment(title: title.flatMap { $0.isEmpty ? nil : $0 } ?? shortTitle(trimmed), task: trimmed)
        }

        return Array(parsed.prefix(maximumAgents))
    }

    private static func shortTitle(_ task: String) -> String {
        let line = task.split(whereSeparator: \.isNewline).first.map(String.init) ?? task
        return line.count > 48 ? String(line.prefix(48)) + "…" : line
    }

    /// How many helpers a call asks for, for the transcript.
    static func count(argumentsJSON: String) -> Int {
        assignments(argumentsJSON: argumentsJSON).count
    }

    // MARK: - Helpers

    /// What each helper is told about its job.
    static func systemPrompt(projectRoot: String) -> String {
        """
        You are a helper agent. Another agent gave you one part of a bigger job in the project at \(projectRoot). Work on it alone: you can't ask questions, and no one sees your work until your report.

        You can only read, with read_file, list_directory, find_files, and search_files. Work efficiently: search before you read, read only the parts you need, and call several tools in one step when they don't depend on each other.

        When you're done, reply with your report and no tool call. The report goes to the other agent, not the user. List concrete findings with file paths and line numbers, say how sure you are of each, and keep it under 500 words. If you couldn't finish, report what you found and what's left.
        """
    }

    /// Sent when a helper runs out of steps.
    static let reportNow = "You've used all your steps. Write your report now from what you've found, with no tool call."

    // MARK: - Reports

    /// What the agent gets back, and what the chat keeps. Each report has a heading the Tasks
    /// panel reads back.
    ///
    /// - Parameter resumable: The titles of helpers that were cut short and can carry on.
    static func resultText(_ reports: [Report], resumable: Set<String> = []) -> String {
        let finished = reports.filter { $0.status == .done }.count
        var text = reports.count == 1
            ? (finished == 1 ? "The helper agent finished." : "The helper agent didn't finish.")
            : "\(finished) of \(reports.count) helper agents finished."

        let unfinished = reports.filter { $0.status != .done && resumable.contains(key(for: $0.title)) }

        if !unfinished.isEmpty {
            let titles = unfinished.map { "\"\($0.title)\"" }.joined(separator: ", ")
            text += " Cut short, with what they had read kept: \(titles). To let them carry on from where they stopped, call \(toolName) again with only those agents, each with exactly the same title. Don't run the finished ones again: their reports below are complete."
        }

        for (index, report) in reports.enumerated() {
            let body = report.text.count > maximumReportLength
                ? String(report.text.prefix(maximumReportLength)) + "\n… [report cut short]"
                : report.text

            text += "\n\n## Agent \(index + 1): \(report.title) — \(heading(for: report))\n\(body)"
        }

        return text
    }

    private static func heading(for report: Report) -> String {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let time = ElapsedTime.text(from: start, to: start.addingTimeInterval(report.duration.rounded()))
        let steps = report.steps == 1 ? "1 step" : "\(report.steps) steps"

        switch report.status {
        case .done: return "done in \(time), \(steps)"
        case .failed: return "failed after \(time), \(steps)"
        case .stopped: return "stopped after \(time), \(steps)"
        }
    }

    /// The reports in a result, read back from their headings.
    static func reports(in result: String) -> [(title: String, status: Report.Status, duration: String, text: String)] {
        var reports: [(title: String, status: Report.Status, duration: String, text: String)] = []
        var current: (title: String, status: Report.Status, duration: String, lines: [String])?

        func close() {
            if let current {
                reports.append((current.title, current.status, current.duration, current.lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }

        for line in result.components(separatedBy: "\n") {
            if let match = line.wholeMatch(of: #/## Agent \d+: (.+) — (done|failed|stopped) (?:in|after) ([^,]+), \d+ steps?/#),
               let status = Report.Status(rawValue: String(match.2)) {
                close()
                current = (String(match.1), status, String(match.3), [])
            } else {
                current?.lines.append(line)
            }
        }

        close()
        return reports
    }
}
