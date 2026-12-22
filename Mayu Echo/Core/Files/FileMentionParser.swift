import Foundation

/// Something the user pulled into a message with `@`.
nonisolated enum ContextMention: Hashable, Sendable {
    /// `@path/to/file.swift`, `@file.swift:10-40`, or `@folder`.
    case path(String, lines: ClosedRange<Int>?)
    /// `@diff` — the project's uncommitted changes.
    case gitDiff
    /// `@https://example.com` — the text of a web page.
    case url(URL)
}

/// Parses `@` mentions out of a composed message, and finds the mention currently being
/// typed so the composer can offer completions. Paths with spaces are quoted:
/// `@"My Project/File.swift"`.
nonisolated enum FileMentionParser {
    static let gitDiffKeyword = "diff"

    /// Punctuation that usually belongs to the sentence, not the mention ("see @Foo.swift.").
    private static let trailingPunctuation = CharacterSet(charactersIn: ",;:.!?)]}'\"")

    /// Every distinct mention, in order of appearance.
    static func mentions(in text: String) -> [ContextMention] {
        var mentions: [ContextMention] = []
        var seen = Set<ContextMention>()
        var index = text.startIndex

        while let atIndex = text[index...].firstIndex(of: "@") {
            let afterAt = text.index(after: atIndex)

            guard isTokenStart(atIndex, in: text), afterAt < text.endIndex else {
                index = afterAt
                continue
            }

            let (token, end) = token(in: text, from: afterAt)

            if let mention = mention(from: token), seen.insert(mention).inserted {
                mentions.append(mention)
            }

            index = end
        }

        return mentions
    }

    /// Every distinct project path mentioned with `@`, in order of appearance.
    static func mentionedPaths(in text: String) -> [String] {
        mentions(in: text).compactMap { mention in
            if case .path(let path, _) = mention {
                return path
            }

            return nil
        }
    }

    /// The text to insert for a path, quoted if it needs to be.
    static func mentionText(forPath path: String) -> String {
        path.contains(where: \.isWhitespace) ? "@\"\(path)\"" : "@\(path)"
    }

    /// The partial mention immediately before the cursor (text end), if the user is mid-typing
    /// one. Returns the query plus the range of `@query` so it can be replaced on selection.
    static func activeMention(in text: String) -> (query: String, range: Range<String.Index>)? {
        // By byte, because this runs on every keystroke and most messages have no "@": going back
        // through a long paste a character at a time made typing lag. An "@" with an accent on it
        // isn't one, which `rest` being cut there would hide, so it's checked as a character too.
        guard let atIndex = text.utf8.lastIndex(of: UInt8(ascii: "@")), text[atIndex] == "@",
              isTokenStart(atIndex, in: text) else {
            return nil
        }

        let rest = text[text.index(after: atIndex)...]

        if rest.first == "\"" {
            let quoted = rest.dropFirst()

            // A closing quote means the mention is finished.
            guard !quoted.contains("\""), !quoted.contains(where: \.isNewline) else {
                return nil
            }

            return (String(quoted), atIndex..<text.endIndex)
        }

        // A completed mention (followed by a space) is no longer being typed.
        guard !rest.contains(where: \.isWhitespace) else {
            return nil
        }

        return (String(rest), atIndex..<text.endIndex)
    }

    /// Only treat "@" as a mention when it starts a word, so emails and decorators in pasted
    /// code don't get misread as file references.
    private static func isTokenStart(_ index: String.Index, in text: String) -> Bool {
        guard index > text.startIndex else {
            return true
        }

        let previous = text[text.index(before: index)]
        return previous.isWhitespace || previous == "("
    }

    private static func token(in text: String, from start: String.Index) -> (Substring, String.Index) {
        func endOfWord(from index: String.Index) -> String.Index {
            text[index...].firstIndex(where: \.isWhitespace) ?? text.endIndex
        }

        if text[start] == "\"" {
            let contentStart = text.index(after: start)
            let lineEnd = text[contentStart...].firstIndex(where: \.isNewline) ?? text.endIndex

            if let closing = text[contentStart..<lineEnd].firstIndex(of: "\"") {
                // Include a line range that follows the quote: @"My File.swift":10-20
                let end = endOfWord(from: closing)
                return (text[start..<end], end)
            }
        }

        let end = endOfWord(from: start)
        return (text[start..<end], end)
    }

    private static func mention(from token: Substring) -> ContextMention? {
        if token.hasPrefix("http://") || token.hasPrefix("https://") {
            let trimmed = trimmingEnd(token)
            return URL(string: trimmed).flatMap { $0.host == nil ? nil : .url($0) }
        }

        var path: String
        var suffix: Substring = ""

        if token.hasPrefix("\""), let closing = token.dropFirst().firstIndex(of: "\"") {
            path = String(token[token.index(after: token.startIndex)..<closing])
            suffix = token[token.index(after: closing)...]
        } else {
            path = trimmingEnd(token)

            if let colon = path.lastIndex(of: ":") {
                suffix = Substring(path[colon...])

                if lineRange(from: suffix) != nil {
                    path = String(path[..<colon])
                }
            }
        }

        guard !path.isEmpty else {
            return nil
        }

        if path == gitDiffKeyword {
            return .gitDiff
        }

        return .path(path, lines: lineRange(from: suffix))
    }

    /// Removes punctuation from the end only. At the start it's part of the path, as in
    /// `.github/workflows` or `../file`.
    private static func trimmingEnd(_ text: Substring) -> String {
        var result = text

        while let last = result.unicodeScalars.last, trailingPunctuation.contains(last) {
            result.unicodeScalars.removeLast()
        }

        return String(result)
    }

    /// Reads `:12` or `:12-40`.
    private static func lineRange(from suffix: Substring) -> ClosedRange<Int>? {
        guard suffix.hasPrefix(":") else {
            return nil
        }

        let parts = trimmingEnd(suffix.dropFirst())
            .split(separator: "-", omittingEmptySubsequences: false)

        guard (1...2).contains(parts.count), let first = Int(parts[0]), first > 0 else {
            return nil
        }

        guard parts.count == 2 else {
            return first...first
        }

        guard let last = Int(parts[1]), last >= first else {
            return nil
        }

        return first...last
    }
}

/// Scores how well a typed query matches a file, so `cdv` finds `ChatDetailView.swift`.
nonisolated enum FuzzyMatcher {
    /// What a query is compared with. Worked out once for each file, because thousands of them
    /// are scored for every letter typed.
    struct Target: Sendable {
        let name: String
        let path: String
        let initials: String
        /// In characters.
        let pathLength: Int

        init(name: String, path: String) {
            self.name = name.lowercased()
            self.path = path.lowercased()
            initials = FuzzyMatcher.initials(of: name)
            pathLength = path.count
        }
    }

    /// Lower is better. Returns nil when it doesn't match at all.
    static func score(name: String, path: String, query: String) -> Int? {
        score(Target(name: name, path: path), lowercasedQuery: query.lowercased())
    }

    static func score(_ target: Target, lowercasedQuery query: String) -> Int? {
        if query.isEmpty || target.name.hasPrefix(query) {
            return 0
        }

        if target.name.contains(query) {
            return 100
        }

        if target.initials.hasPrefix(query) {
            return 200
        }

        if target.path.contains(query) {
            return 300
        }

        return subsequenceGap(query, in: target.name).map { 400 + $0 }
    }

    /// `ChatDetailView.swift` → `cdvs`. Underscores, dashes, dots, and spaces also start words.
    private static func initials(of name: String) -> String {
        var result = ""
        var previous: Character?

        for character in name {
            let startsWord = previous.map {
                !$0.isLetter && !$0.isNumber || (character.isUppercase && !$0.isUppercase)
            } ?? true

            if startsWord, character.isLetter || character.isNumber {
                result.append(character)
            }

            previous = character
        }

        return result.lowercased()
    }

    /// How spread out the query's letters are in the text, or nil if they aren't all there.
    private static func subsequenceGap(_ query: String, in text: String) -> Int? {
        var position = text.startIndex
        var gap = 0

        for character in query {
            guard let match = text[position...].firstIndex(of: character) else {
                return nil
            }

            gap += text.distance(from: position, to: match)
            position = text.index(after: match)
        }

        return gap
    }
}
