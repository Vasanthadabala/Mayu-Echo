import Foundation

/// Matches project paths against the glob patterns used in rule files, like `src/**/*.ts`.
nonisolated struct GlobPattern: Sendable {
    private let regex: NSRegularExpression?
    private let matchesNameOnly: Bool

    init(_ pattern: String) {
        let trimmed = pattern.trimmingCharacters(in: .whitespaces)
        // As in .gitignore, a pattern without a slash matches a file name in any folder.
        matchesNameOnly = !trimmed.contains("/")
        regex = trimmed.isEmpty ? nil : try? NSRegularExpression(pattern: Self.regexPattern(for: trimmed))
    }

    func matches(_ path: String) -> Bool {
        guard let regex else {
            return false
        }

        let subject = matchesNameOnly ? (path as NSString).lastPathComponent : path
        return regex.firstMatch(in: subject, range: NSRange(subject.startIndex..., in: subject)) != nil
    }

    private static func regexPattern(for glob: String) -> String {
        let characters = Array(glob.hasPrefix("/") ? String(glob.dropFirst()) : glob)
        var pattern = "^"
        var braceDepth = 0
        var index = 0

        while index < characters.count {
            let character = characters[index]

            switch character {
            case "*" where index + 1 < characters.count && characters[index + 1] == "*":
                index += 1

                if index + 1 < characters.count, characters[index + 1] == "/" {
                    // `**/` also matches no folders at all, so `src/**/a.ts` covers `src/a.ts`.
                    pattern += "(?:.*/)?"
                    index += 1
                } else {
                    pattern += ".*"
                }
            case "*":
                pattern += "[^/]*"
            case "?":
                pattern += "[^/]"
            case "{":
                pattern += "(?:"
                braceDepth += 1
            case "}" where braceDepth > 0:
                pattern += ")"
                braceDepth -= 1
            case "," where braceDepth > 0:
                pattern += "|"
            default:
                pattern += NSRegularExpression.escapedPattern(for: String(character))
            }

            index += 1
        }

        return pattern + "$"
    }
}
