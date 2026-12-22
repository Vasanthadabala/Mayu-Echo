import Foundation

/// Decides whether a model-proposed shell command may run without asking.
///
/// Order matters: a risky command always asks, even in Auto mode and even if it matches the
/// user's allowlist. This is a guard rail against accidents, not a security boundary — a
/// shell offers endless ways to disguise a command, so anything unclear falls through to
/// asking.
nonisolated enum CommandPolicy {
    enum Decision: Equatable, Sendable {
        case run
        /// `reason` is set when the command was flagged as risky, so the UI can explain why.
        case ask(reason: String?)
    }

    static func decision(
        for command: String,
        mode: AgentMode,
        requireConfirmation: Bool,
        allowlist: [String]
    ) -> Decision {
        guard !mode.isReadOnly else {
            return .ask(reason: nil)
        }

        if let reason = riskReason(for: command) {
            return .ask(reason: reason)
        }

        if isAllowlisted(command, allowlist: allowlist) {
            return .run
        }

        return mode.autoRunCommands && !requireConfirmation ? .run : .ask(reason: nil)
    }

    // MARK: - Allowlist

    /// An entry matches whole words from the start: `npm test` allows `npm test -- --watch`
    /// but not `npm testing`. Anything that chains, redirects, or substitutes never matches,
    /// because the part after the operator was never approved (`npm test && …`).
    static func isAllowlisted(_ command: String, allowlist: [String]) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmed.isEmpty, !containsShellOperators(trimmed) else {
            return false
        }

        let words = trimmed.split(whereSeparator: \.isWhitespace)

        return allowlist.contains { entry in
            let entryWords = entry.split(whereSeparator: \.isWhitespace)
            return !entryWords.isEmpty && words.starts(with: entryWords)
        }
    }

    static func containsShellOperators(_ command: String) -> Bool {
        let operators: Set<Character> = [";", "&", "|", "<", ">", "`", "$", "(", ")", "{", "}", "\n", "\r", "\\"]
        return command.contains { operators.contains($0) }
    }

    // MARK: - Risk detection

    private static let riskyPatterns: [(pattern: String, reason: String)] = [
        (#"(^|[\s;&|(`'"/])sudo\s"#, "Runs with administrator rights"),
        // "\rm" is `rm` too, without the user's alias for it.
        (#"(^|[\s;&|(`'"/\\])rm\s+(\S+\s+)*-{1,2}(\w*[rRf]|recursive|force)"#, "Deletes files permanently"),
        // With a wildcard, a list, a variable or another command's output, one `rm` can delete
        // many files, and which ones can't be told from the command. An empty "{}" is where
        // `find` and similar put a file's name, which has rules of its own below.
        (#"(^|[\s;&|(`'"/\\])rm\s+[^;&|]*([*?$`]|\{(?!\}))"#, "Deletes files permanently"),
        (#"\bfind\b.*\s(-delete|-(exec|ok)(dir)?\s+(\S*/)?(rm|unlink))\b"#, "Deletes files permanently"),
        (#"\bfd\b.*\s(-x|-X|--exec|--exec-batch)[\s=]+(\S*/)?(rm|unlink)\b"#, "Deletes files permanently"),
        (#"\brsync\b.*\s--(delete|remove-source-files)"#, "Deletes files permanently"),
        (#"\b(xargs|parallel)\b.*\b(rm|unlink)\b"#, "Deletes files permanently"),
        (#"\bgit\b.*\bpush\b.*(\s--force|\s-[A-Za-z]*f[A-Za-z]*\b|\s\+\S)"#, "Force-pushes and can overwrite remote history"),
        (#"\bgit\b.*\bpush\b.*\s(--delete|-d|--mirror|--prune)\b"#, "Deletes branches on the remote"),
        (#"\bgit\b.*\bpush\b\s+(\S+\s+)*:\S"#, "Deletes a branch on the remote"),
        (#"\bgit\b.*\breset\b.*--hard"#, "Discards uncommitted work"),
        (#"\bgit\b.*\b(checkout|switch)\b.*\s(-f|--force|--discard-changes)\b"#, "Discards uncommitted work"),
        (#"\bgit\b.*\bclean\b.*\s-{1,2}(\w*f|force)"#, "Deletes untracked files"),
        // A folder, a wildcard, or everything. One named file is left to the usual rules.
        (#"\bgit\b.*\b(checkout|restore)\b(\s+[^\s;&|]+)*\s+(--\s+)?['"]?(\.|:/|[^\s;&|]*\*[^\s;&|]*|[^\s;&|]*/)['"]?(\s|[;&|]|$)"#, "Discards uncommitted work"),
        (#"\bgit\b.*\bbranch\b.*\s(-[A-Za-z]*D[A-Za-z]*|--delete\s+--force|--force\s+--delete)\b"#, "Deletes a branch that may not be merged"),
        (#"\bgit\b.*\bstash\b\s+(drop|clear)\b"#, "Deletes stashed work"),
        (#"\b(curl|wget)\b[^|]*\|\s*(sudo\s+)?(\S*/)?(env\s+)?(\S*/)?(ba|z|k|da)?sh\b"#, "Downloads a script and runs it"),
        // sh -c "$(curl …)", bash <(curl …) and eval "$(curl …)".
        (#"\b((ba|z|k|da)?sh|eval|source)\b.*(\$\(|`|<\()\s*(curl|wget)\b"#, "Downloads a script and runs it"),
        (#"\b(mkfs(\.\w+)?|newfs\w*)\b|\bdd\b.*\bof="#, "Can overwrite a disk"),
        (#"\bdiskutil\b.*\b(erase|partition|reformat|zero)\w*"#, "Can erase a disk"),
        (#">\s*/dev/(r?disk|sd)"#, "Can overwrite a disk"),
        (#"\bch(mod|own)\b.*\s-{1,2}(\w*R|recursive)\b"#, "Changes permissions on many files"),
        (#"(^|[\s;&|(`])(shutdown|reboot|halt)\b"#, "Shuts down or restarts this Mac"),
        // With any options in between, like `pnpm --filter app publish` and `cargo +nightly publish`.
        (#"\b(npm|yarn|pnpm|bun|cargo|gem|twine|uv|poetry|lerna)\b(\s+[-+][^\s;&|]+(\s+[^\s;&|-][^\s;&|]*)?)*\s+(publish|push|upload)\b"#, "Publishes a package publicly"),
        (#"\bpod\s+trunk\s+push\b"#, "Publishes a package publicly"),
        (#":\s*\(\s*\)\s*\{"#, "Looks like a fork bomb"),
        (#"\bsecurity\b.*\b(find|dump|export|delete)-\w+"#, "Reads or changes the keychain")
    ]

    private static let compiledPatterns: [(regex: NSRegularExpression, reason: String)] = riskyPatterns.compactMap { entry in
        // A command can go over several lines, so `.` has to match line breaks too.
        (try? NSRegularExpression(pattern: entry.pattern, options: [.dotMatchesLineSeparators])).map { ($0, entry.reason) }
    }

    /// Exposed so a test can prove every pattern compiles; a typo would otherwise silently
    /// disable that check.
    static var allPatternsCompile: Bool {
        compiledPatterns.count == riskyPatterns.count
    }

    /// Why a command is risky, or nil if nothing matched.
    static func riskReason(for command: String) -> String? {
        let range = NSRange(command.startIndex..., in: command)

        return compiledPatterns.first { entry in
            entry.regex.firstMatch(in: command, range: range) != nil
        }?.reason
    }
}
