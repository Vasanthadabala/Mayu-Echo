import Foundation

/// One rule file, including the header fields Cursor uses in `.cursor/rules/*.mdc`.
nonisolated struct ProjectRule: Equatable, Sendable {
    var name: String
    var description: String?
    var globs: [String] = []
    var alwaysApply = false
    var body: String

    /// Reads a rule file. A file without a header has no conditions, so it always applies.
    static func parse(name: String, text: String) -> ProjectRule {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else {
            return ProjectRule(
                name: name,
                alwaysApply: true,
                body: normalized.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        var rule = ProjectRule(
            name: name,
            body: lines[(end + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        )
        var currentKey = ""

        for line in lines[1..<end] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // A YAML list continues the previous key:  globs:\n  - "*.ts"
            if trimmed.hasPrefix("- ") {
                if currentKey == "globs" {
                    rule.globs += globList(String(trimmed.dropFirst(2)))
                }
                continue
            }

            guard let colon = trimmed.firstIndex(of: ":") else {
                continue
            }

            currentKey = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
            let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)

            switch currentKey {
            case "description":
                let description = unquoted(value)
                rule.description = description.isEmpty ? nil : description
            case "globs":
                rule.globs += globList(value)
            case "alwaysApply":
                rule.alwaysApply = value.lowercased() == "true"
            default:
                break
            }
        }

        return rule
    }

    /// Splits `*.ts, *.tsx` or `["*.ts", "*.tsx"]`, but not the comma inside `*.{ts,tsx}`.
    private static func globList(_ value: String) -> [String] {
        let list = value.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        var items = [""]
        var braceDepth = 0

        for character in list {
            switch character {
            case "{": braceDepth += 1
            case "}": braceDepth -= 1
            default: break
            }

            if character == ",", braceDepth == 0 {
                items.append("")
            } else {
                items[items.count - 1].append(character)
            }
        }

        return items.map(unquoted).filter { !$0.isEmpty }
    }

    private static func unquoted(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }
}

/// Finds a project's instructions for AI agents, including the formats other tools use, so
/// an existing setup works without changes.
nonisolated enum ProjectRulesLoader {
    /// Checked in order. Only the first is used, because projects often keep identical copies
    /// of the same instructions for different tools.
    private static let rootFileNames = ["AGENTS.md", "CLAUDE.md", ".cursorrules", ".mayurules"]
    private static let ruleDirectories = [".mayu/rules", ".cursor/rules"]
    private static let maximumRootCharacters = 6_000
    private static let maximumRuleCharacters = 6_000
    private static let maximumRuleFiles = 100

    /// The rules section of the system prompt, or an empty string if there are none. The
    /// caller must already hold the security scope for `rootURL`.
    ///
    /// - Parameter activePaths: Files involved in this request, used to match rule globs.
    static func promptSection(at rootURL: URL, activePaths: [String]) -> String {
        [rootInstructions(at: rootURL), rulesSection(rules(at: rootURL), activePaths: activePaths)]
            .compactMap(\.self)
            .joined()
    }

    static func rulesSection(_ rules: [ProjectRule], activePaths: [String]) -> String? {
        var applied = ""
        var available: [String] = []

        for rule in rules where !rule.body.isEmpty {
            let matchesActivePath = rule.globs.contains { glob in
                let pattern = GlobPattern(glob)
                return activePaths.contains(where: pattern.matches)
            }

            if rule.alwaysApply || matchesActivePath {
                let section = "\n## \(rule.name)\n\(rule.body)\n"

                if applied.count + section.count <= maximumRuleCharacters {
                    applied += section
                } else {
                    // Too long to include, so let the agent read it when it needs to.
                    available.append("- \(rule.name)\(rule.description.map { ": \($0)" } ?? "")")
                }
            } else if let description = rule.description {
                available.append("- \(rule.name): \(description)")
            } else if !rule.globs.isEmpty {
                available.append("- \(rule.name): applies to \(rule.globs.joined(separator: ", "))")
            }
        }

        var output = ""

        if !applied.isEmpty {
            output += "\n\n# Project rules\nFollow these rules from the user's project.\n\(applied)"
        }

        if !available.isEmpty {
            output += "\n\n# More project rules\nBefore working on something one of these covers, read the rule file with read_file.\n"
                + available.joined(separator: "\n")
        }

        return output.isEmpty ? nil : output
    }

    private static func rootInstructions(at rootURL: URL) -> String? {
        for name in rootFileNames {
            guard let text = readText(at: rootURL.appendingPathComponent(name)) else {
                continue
            }

            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

            guard !trimmed.isEmpty else {
                continue
            }

            let clipped = trimmed.count > maximumRootCharacters
                ? String(trimmed.prefix(maximumRootCharacters)) + "\n… [read \(name) for the rest]"
                : trimmed

            return """


            # Project instructions (from \(name))
            The user's project defines these rules. Follow them — they take precedence over your defaults.

            \(clipped)
            """
        }

        return nil
    }

    private static func rules(at rootURL: URL) -> [ProjectRule] {
        ruleDirectories.flatMap { directory -> [ProjectRule] in
            let directoryURL = rootURL.appendingPathComponent(directory, isDirectory: true)
            let paths = (try? FileManager.default.subpathsOfDirectory(atPath: directoryURL.path)) ?? []

            return paths
                .filter { ["md", "mdc"].contains(($0 as NSString).pathExtension.lowercased()) }
                .sorted()
                .prefix(maximumRuleFiles)
                .compactMap { path in
                    readText(at: directoryURL.appendingPathComponent(path)).map {
                        ProjectRule.parse(name: "\(directory)/\(path)", text: $0)
                    }
                }
        }
    }

    private static func readText(at url: URL) -> String? {
        // Bounded: only the start of a rules file is used, and it's read on every turn.
        ProjectFileAccess.boundedData(atPath: url.path, maxBytes: 1_000_000).flatMap { String(data: $0, encoding: .utf8) }
    }
}
