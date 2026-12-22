import Foundation

/// Writing code in the file editor with the chat's model, as Cursor does: a suggestion for
/// what comes next, accepted with Tab, and a rewrite of the selected lines from a short
/// instruction (⌘K).
nonisolated enum CodeAssist {
    /// What comes next at the cursor.
    struct CompletionRequest: Equatable, Sendable {
        /// Relative to the project, for the model to know what it's looking at.
        let path: String
        /// The text before the cursor, cut to its last few thousand characters.
        let prefix: String
        /// The text after the cursor, cut to its first few thousand characters.
        let suffix: String
    }

    /// New code for some lines, or for the place the cursor is.
    struct EditRequest: Equatable, Sendable {
        let path: String
        let before: String
        /// Whole lines. Empty to write new code at the cursor.
        let selection: String
        let after: String
        let instruction: String
        /// What the new lines should start with, going by the lines around them.
        var indentation = ""
    }

    static let prefixLimit = 6_000
    static let suffixLimit = 2_000
    /// Context sent on each side of the lines being edited.
    static let editContextLimit = 6_000
    /// More than this is too much to rewrite well in one go.
    static let selectionLimit = 40_000
    static let maximumSuggestionLines = 12

    private static let cursor = "<|cursor|>"

    // MARK: - Suggestions

    /// The request for a suggestion at `location` (in UTF-16 units, as `NSString` counts).
    ///
    /// Reads only the stretch around the cursor, not the whole file: it's asked for on every
    /// keystroke, in files of up to 2 MB.
    static func completionRequest(text: NSString, location: Int, path: String) -> CompletionRequest {
        let location = min(max(location, 0), text.length)
        // Enough UTF-16 units for the limits in characters, which are trimmed to below.
        let start = max(0, location - prefixLimit * 4)
        let end = min(text.length, location + suffixLimit * 4)
        let before = text.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: location - start))
        let after = text.rangeOfComposedCharacterSequences(for: NSRange(location: location, length: end - location))
        let prefix = text.substring(with: NSRange(location: before.location, length: location - before.location))
        let suffix = text.substring(with: NSRange(location: location, length: NSMaxRange(after) - location))

        return CompletionRequest(
            path: path,
            prefix: tail(of: prefix, limit: prefixLimit),
            suffix: head(of: suffix, limit: suffixLimit)
        )
    }

    /// Whether to suggest anything here. Only at the end of a line, or before closing
    /// brackets and quotes, as editors do: in the middle of a word, a suggestion gets in the way.
    static func shouldSuggest(_ request: CompletionRequest) -> Bool {
        let lineAfter = request.suffix.prefix { !$0.isNewline }
        let closing = Set(" \t)]}>;,\"'`")
        return lineAfter.allSatisfy(closing.contains)
    }

    static func completionMessages(for request: CompletionRequest) -> [LLMMessage] {
        [
            LLMMessage(role: .system, content: """
            You complete code. The user sends a file with \(cursor) where their cursor is. Reply with only the text to type at the cursor: usually the rest of the line, or the next few lines when what comes next is clear. Match the file's style and indentation. Never repeat text that's already before or after the cursor. No explanations and no code fences. If nothing obvious belongs there, reply with nothing at all.
            """),
            LLMMessage(role: .user, content: "File: \(request.path)\n\n\(request.prefix)\(cursor)\(request.suffix)")
        ]
    }

    /// The suggestion to show, from the model's reply: without any code fence, without what's
    /// already before or after the cursor, and at most a few lines. Empty for none.
    static func cleanedCompletion(_ reply: String, for request: CompletionRequest) -> String {
        var text = withoutCodeFence(reply).replacingOccurrences(of: cursor, with: "")
        let lineBefore = currentLine(before: request.prefix)

        // Models often write the whole line again, from its start.
        if !lineBefore.isEmpty, text.hasPrefix(lineBefore) {
            text.removeFirst(lineBefore.count)
        } else {
            let typed = lineBefore.trimmingCharacters(in: .whitespaces)
            let reply = text.drop { $0 == " " || $0 == "\t" }

            if !typed.isEmpty, reply.hasPrefix(typed) {
                text = String(reply.dropFirst(typed.count))
            }
        }

        var lines = text.components(separatedBy: "\n")

        while lines.count > 1, lines.last?.allSatisfy(\.isWhitespace) == true {
            lines.removeLast()
        }

        // Or the lines that come after, which are already there.
        let following = request.suffix
            .components(separatedBy: "\n")
            .dropFirst()
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for count in stride(from: min(lines.count - 1, following.count), through: 1, by: -1) {
            let tail = lines.suffix(count).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

            if Array(following.prefix(count)) == tail {
                lines.removeLast(count)
                break
            }
        }

        // And the closing brackets after the cursor on the same line.
        let lineAfter = String(request.suffix.prefix { !$0.isNewline }).trimmingCharacters(in: .whitespaces)

        if lines.count == 1, !lineAfter.isEmpty, lines[0].hasSuffix(lineAfter) {
            lines[0].removeLast(lineAfter.count)
        }

        text = lines.prefix(maximumSuggestionLines).joined(separator: "\n")

        // Trailing spaces and blank lines would only be clutter.
        while let last = text.last, last.isWhitespace {
            text.removeLast()
        }

        return text.allSatisfy(\.isWhitespace) ? "" : text
    }

    // MARK: - Edits

    static func editMessages(for request: EditRequest) -> [LLMMessage] {
        let fence = fence(for: request.before + request.selection + request.after)
        let language = (request.path as NSString).pathExtension
        let isInsertion = request.selection.isEmpty

        let task = isInsertion
            ? "Reply with only the new lines of code to put at the marked place. Indent them to fit."
            : "Reply with only the new version of the marked lines. It replaces them exactly, so keep their indentation and leave out the code around them."

        let marked = isInsertion
            ? "\(fence)\(language)\n\(tail(of: request.before, limit: editContextLimit))\(cursor)\n\(head(of: request.after, limit: editContextLimit))\n\(fence)"
            : """
            Code before the lines:
            \(fence)\(language)
            \(tail(of: request.before, limit: editContextLimit))
            \(fence)

            The lines to change:
            \(fence)\(language)
            \(request.selection)
            \(fence)

            Code after the lines:
            \(fence)\(language)
            \(head(of: request.after, limit: editContextLimit))
            \(fence)
            """

        return [
            LLMMessage(role: .system, content: """
            You edit code in the user's file, following their instruction. \(task) No explanations and no code fences. Change only what the instruction asks for, and match the file's style.
            """),
            LLMMessage(role: .user, content: """
            File: \(request.path)\(isInsertion ? " (the cursor is at \(cursor))" : "")

            \(marked)

            Instruction: \(request.instruction)
            """)
        ]
    }

    /// The lines to put in, from the model's reply: without a code fence, indented like the
    /// lines they replace, and ending the way those did.
    static func cleanedEdit(_ reply: String, for request: EditRequest) -> String {
        var text = withoutCodeFence(reply).replacingOccurrences(of: cursor, with: "")

        // Leading blank lines are never wanted, but leading spaces may be the indentation.
        while text.hasPrefix("\n") {
            text.removeFirst()
        }

        while let last = text.last, last.isWhitespace {
            text.removeLast()
        }

        guard !text.isEmpty else {
            return ""
        }

        // A model that drops the indentation of code that had some gets it back.
        let wanted = request.indentation
        if !wanted.isEmpty, indentation(of: text).isEmpty {
            text = text
                .components(separatedBy: "\n")
                .map { $0.isEmpty ? $0 : wanted + $0 }
                .joined(separator: "\n")
        }

        // As the lines themselves end, or else as the line before them does: at the end of a file
        // there may be nothing in or after the selection to go by.
        let nearest = [request.selection, request.after, request.before].first(where: { $0.utf8.contains(0x0A) }) ?? ""
        let lineEnding = nearest.contains("\r\n") ? "\r\n" : "\n"

        if lineEnding == "\r\n" {
            text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
        }

        // Lines end with a line break, unless they were the last in a file without one.
        if request.selection.isEmpty || endsWithLineBreak(request.selection) {
            text += lineEnding
        }

        return text
    }

    // MARK: - Indentation

    /// What one level of indentation is in this text: a tab, or the smallest run of spaces
    /// that starts an indented line. Four spaces if there's nothing to go by.
    static func indentUnit(in text: String) -> String {
        var tabs = 0
        var smallest = Int.max

        for line in text.split(separator: "\n", omittingEmptySubsequences: true).prefix(2_000) {
            if line.hasPrefix("\t") {
                tabs += 1
            } else {
                let spaces = line.prefix { $0 == " " }.count

                if spaces >= 2, spaces < smallest, line.count > spaces {
                    smallest = spaces
                }
            }
        }

        if smallest == Int.max {
            return tabs > 0 ? "\t" : "    "
        }

        return tabs > 10 ? "\t" : String(repeating: " ", count: min(smallest, 8))
    }

    /// The spaces and tabs at the start of the first line that has something else.
    static func indentation(of text: String) -> String {
        let line = text.split(separator: "\n").first { !$0.allSatisfy(\.isWhitespace) } ?? ""
        return String(line.prefix { $0 == " " || $0 == "\t" })
    }

    /// Whether the text's last line is ended. `hasSuffix("\n")` misses "\r\n", which Swift
    /// counts as one character.
    static func endsWithLineBreak(_ text: String) -> Bool {
        text.unicodeScalars.last == "\n"
    }

    /// The line the cursor is on, up to the cursor.
    static func currentLine(before prefix: String) -> String {
        String(prefix.reversed().prefix { !$0.isNewline }.reversed())
    }

    // MARK: - Helpers

    /// The reply without the code fence models often put around it anyway.
    static func withoutCodeFence(_ reply: String) -> String {
        var lines = reply.components(separatedBy: "\n")

        while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeFirst()
        }

        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeLast()
        }

        guard let first = lines.first?.trimmingCharacters(in: .whitespaces), first.hasPrefix("```") else {
            return reply
        }

        lines.removeFirst()

        if let last = lines.last?.trimmingCharacters(in: .whitespaces), last.hasPrefix("```") {
            lines.removeLast()
        }

        return lines.joined(separator: "\n")
    }

    /// A fence longer than any run of backticks in the code, so the code can't close it.
    private static func fence(for code: String) -> String {
        var longest = 0
        var current = 0

        for character in code {
            current = character == "`" ? current + 1 : 0
            longest = max(longest, current)
        }

        return String(repeating: "`", count: max(3, longest + 1))
    }

    /// The end of the text, starting at a line if it has to be cut.
    private static func tail(of text: String, limit: Int) -> String {
        guard text.count > limit else {
            return text
        }

        let cut = text.suffix(limit)
        return cut.firstIndex(of: "\n").map { String(cut[cut.index(after: $0)...]) } ?? String(cut)
    }

    /// The start of the text, ending at a line if it has to be cut.
    private static func head(of text: String, limit: Int) -> String {
        guard text.count > limit else {
            return text
        }

        let cut = text.prefix(limit)
        return cut.lastIndex(of: "\n").map { String(cut[..<$0]) } ?? String(cut)
    }
}
