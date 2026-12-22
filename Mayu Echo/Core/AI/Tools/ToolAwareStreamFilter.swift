import Foundation

/// Lets a model that writes tool calls as plain text still stream its reply.
///
/// Without this, the whole reply has to be held back until it's finished, so a raw tool call
/// never appears in the chat. This passes text through as it arrives and holds back only a
/// part that could turn out to be a tool call.
nonisolated struct ToolAwareStreamFilter {
    private(set) var fullText = ""
    /// Text not shown yet, because it might be (the start of) a tool call.
    private var held = ""
    private var state = State.start
    /// How much of `fullText` is the model's thinking, which never holds a tool call. In Unicode
    /// scalars, not characters: a character can be split between two tokens, as with many emoji
    /// and Indic vowel signs, and was then counted twice. The answer lost its start, and any tool
    /// call there with it.
    private var thinkingLength = 0
    /// How many characters were added to the end of `held` since a candidate was last searched
    /// for its closing fence, or nil if it hasn't been searched yet. Only that part needs
    /// searching again, so a long candidate isn't rescanned on every token.
    private var unsearchedCount: Int?

    private enum State {
        /// At the very start, until it's clear whether the reply opens with thinking.
        case start
        /// Inside the model's thinking. It's shown as thinking, not as the answer, and a code
        /// fence in it must not throw off where the answer's blocks start and end.
        case thinking(close: String)
        case prose
        /// Inside an ordinary code block, which streams normally until its closing fence.
        case codeBlock
        /// Inside something that might be a tool call. Nothing is shown until it's resolved.
        case candidate
        /// Found a tool call. Nothing after it is shown.
        case toolCall
    }

    private static let fence = "```"

    /// Adds newly generated text and returns whatever is now safe to show.
    mutating func consume(_ token: String) -> String {
        fullText += token
        held += token
        unsearchedCount = unsearchedCount.map { $0 + token.count }
        return advance()
    }

    /// Call when generation ends. Returns the remaining text to show and any tool calls.
    mutating func finish() -> (text: String, calls: [ToolCallRequest]) {
        // Only the answer can call a tool: thinking often talks about the calls it'll make.
        let answer = String(fullText.unicodeScalars.dropFirst(thinkingLength))

        if case .thinking = state {
            let remainder = held
            held = ""
            return (remainder, [])
        }

        if let parsed = LocalToolProtocol.parseToolCalls(in: answer) {
            // Held text belongs to the call, except for any prose in front of it.
            let remainder = LocalToolProtocol.parseToolCalls(in: held).map(\.precedingText) ?? ""
            held = ""
            return (remainder, parsed.calls)
        }

        let remainder = held
        held = ""
        return (remainder, [])
    }

    private mutating func advance() -> String {
        var output = ""

        // Each pass either uses up some of `held` or stops to wait for more text.
        while !held.isEmpty {
            switch state {
            case .toolCall:
                return output

            case .start:
                let trimmed = held.drop(while: \.isWhitespace)

                guard !trimmed.isEmpty else {
                    return output
                }

                if let (_, close) = ReasoningText.tags.first(where: { trimmed.hasPrefix($0.0) }) {
                    state = .thinking(close: close)
                } else if ReasoningText.tags.contains(where: { $0.0.hasPrefix(trimmed) }) {
                    // Maybe the start of a thinking tag, split between tokens.
                    return output
                } else {
                    state = .prose
                }

            case .thinking(let close):
                guard let end = held.range(of: close) else {
                    let released = releaseAllButPartialMarker(close)
                    thinkingLength += released.unicodeScalars.count
                    output += released
                    return output
                }

                let thinking = held[..<end.upperBound]
                thinkingLength += thinking.unicodeScalars.count
                output += thinking
                held.removeSubrange(..<end.upperBound)
                state = .prose

            case .prose:
                guard let marker = nextMarker() else {
                    output += releaseAllButPartialMarker(Self.fence, LocalToolProtocol.openTag)
                    return output
                }

                output += held[..<marker.range.lowerBound]
                held.removeSubrange(..<marker.range.lowerBound)

                if marker.isTag {
                    state = .toolCall
                    return output
                }

                // The text after a fence names its language, which needs the whole line.
                guard let newline = held.firstIndex(where: \.isNewline) else {
                    return output
                }

                let language = held[held.index(held.startIndex, offsetBy: Self.fence.count)..<newline]
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()

                if language == LocalToolProtocol.fenceTag {
                    state = .toolCall
                } else if LocalToolProtocol.mayContainToolCall(fenceInfo: language) {
                    state = .candidate
                    unsearchedCount = nil
                } else {
                    // Release the opening line, so its fence isn't mistaken for the closing one.
                    output += held[...newline]
                    held.removeSubrange(...newline)
                    state = .codeBlock
                }

            case .codeBlock:
                guard let close = held.range(of: Self.fence) else {
                    output += releaseAllButPartialMarker(Self.fence)
                    return output
                }

                output += held[..<close.upperBound]
                held.removeSubrange(..<close.upperBound)
                state = .prose

            case .candidate:
                let bodyStart = held.index(held.startIndex, offsetBy: Self.fence.count)
                // Start a fence's length before the new text, in case the fence was split
                // between tokens. Stepping back from the end costs only as much as the new text.
                let searchStart = unsearchedCount.flatMap {
                    held.index(held.endIndex, offsetBy: -($0 + Self.fence.count), limitedBy: bodyStart)
                } ?? bodyStart

                guard let close = held.range(of: Self.fence, range: searchStart..<held.endIndex) else {
                    unsearchedCount = 0
                    return output
                }

                unsearchedCount = nil

                if LocalToolProtocol.parseToolCalls(in: String(held[..<close.upperBound])) != nil {
                    state = .toolCall
                    return output
                }

                // It was ordinary JSON after all, so show it.
                output += held[..<close.upperBound]
                held.removeSubrange(..<close.upperBound)
                state = .prose
            }
        }

        return output
    }

    private func nextMarker() -> (range: Range<String.Index>, isTag: Bool)? {
        let fenceRange = held.range(of: Self.fence)
        let tagRange = held.range(of: LocalToolProtocol.openTag)

        switch (fenceRange, tagRange) {
        case (let fence?, let tag?):
            return tag.lowerBound < fence.lowerBound ? (tag, true) : (fence, false)
        case (let fence?, nil):
            return (fence, false)
        case (nil, let tag?):
            return (tag, true)
        case (nil, nil):
            return nil
        }
    }

    /// Releases held text, except for an ending that could be the start of a marker that was
    /// split across two tokens.
    private mutating func releaseAllButPartialMarker(_ markers: String...) -> String {
        let longestPartial = markers.map { marker in
            (1..<marker.count).reversed().first { held.hasSuffix(marker.prefix($0)) } ?? 0
        }.max() ?? 0

        let released = String(held.dropLast(longestPartial))
        held = String(held.suffix(longestPartial))
        return released
    }
}
