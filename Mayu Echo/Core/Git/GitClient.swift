import Foundation

nonisolated struct GitResult: Sendable {
    let output: String
    let errorOutput: String
    let exitCode: Int32

    var succeeded: Bool {
        exitCode == 0
    }

    /// What to show when a command fails. Git usually explains itself on stderr, but some
    /// commands (like `commit` with nothing staged) use stdout instead.
    var failureMessage: String {
        let message = [errorOutput, output]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }

        return message ?? "Git failed (exit code \(exitCode))."
    }
}

/// Runs git for the review panel, `@diff`, and prompt context.
///
/// Uses a real git binary rather than `/usr/bin/git`, which doesn't work inside the App
/// Sandbox (see `DeveloperToolPaths`), and opens the project's security scope first.
nonisolated enum GitClient {
    /// Long enough for a slow commit hook. A command still running after this is stuck (on a
    /// lock, say, or a network drive) and would otherwise block its caller forever.
    static let defaultTimeout: TimeInterval = 120

    /// How much of each stream is kept. Anything past this is read and thrown away, so a huge
    /// diff (like a regenerated lockfile) can't use up memory.
    private static let maximumOutputBytes = 16_000_000

    static func run(
        _ arguments: [String],
        in projectPath: String,
        bookmarkData: Data?,
        timeout: TimeInterval = defaultTimeout
    ) -> GitResult {
        guard let executable = DeveloperToolPaths.gitExecutable else {
            return GitResult(
                output: "",
                errorOutput: "Git isn't installed. Install Xcode or the Command Line Tools to see changes here.",
                exitCode: -1
            )
        }

        return ProjectFileAccess.withSecurityScope(bookmarkData: bookmarkData) {
            let process = Process()
            let outputPipe = Pipe()
            let errorPipe = Pipe()

            process.executableURL = executable
            // quotePath=false keeps non-English file names readable instead of "\303\251".
            process.arguments = ["-C", projectPath, "-c", "core.quotePath=false", "-c", "color.ui=false", "-c", "core.fsmonitor=false"] + arguments
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = outputPipe
            process.standardError = errorPipe

            var environment = DeveloperToolPaths.environment()
            // Status checks run every few seconds. Without this they can briefly lock the
            // index and make the user's own git commands fail.
            environment["GIT_OPTIONAL_LOCKS"] = "0"
            // An app opened from the Finder has only the system's folders on its path, so a
            // commit hook that runs node or swiftlint couldn't find them.
            environment["PATH"] = (DeveloperToolPaths.directories + [environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"])
                .joined(separator: ":")
            process.environment = environment

            let exited = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in exited.signal() }

            // Read both pipes at once: if one fills up while we wait on the other, git blocks.
            let outputData = DataBox(limit: maximumOutputBytes)
            let errorData = DataBox(limit: maximumOutputBytes)
            let drained = DispatchGroup()
            read(outputPipe, into: outputData, group: drained)
            read(errorPipe, into: errorData, group: drained)

            do {
                try process.run()
            } catch {
                stopReading(outputPipe, errorPipe)
                return GitResult(output: "", errorOutput: error.localizedDescription, exitCode: -1)
            }

            let deadline = DispatchTime.now() + timeout

            guard exited.wait(timeout: deadline) == .success else {
                process.terminate()

                if exited.wait(timeout: .now() + 2) == .timedOut {
                    kill(process.processIdentifier, SIGKILL)
                    exited.wait()
                }

                stopReading(outputPipe, errorPipe)

                return GitResult(
                    output: "",
                    errorOutput: "Git took longer than \(Int(timeout)) seconds, so it was stopped.",
                    exitCode: -1
                )
            }

            // The output normally ends as git exits, but something it started (like a hook)
            // can keep the pipes open, so this waits no longer than the time limit.
            _ = drained.wait(timeout: max(deadline, .now() + 2))
            stopReading(outputPipe, errorPipe)

            return GitResult(
                output: String(decoding: outputData.value, as: UTF8.self),
                errorOutput: String(decoding: errorData.value, as: UTF8.self),
                exitCode: process.terminationStatus
            )
        }
    }

    private static func read(_ pipe: Pipe, into box: DataBox, group: DispatchGroup) {
        group.enter()

        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData

            guard !data.isEmpty else {
                // End of file. Clearing the handler stops it from firing again, so the group
                // is left exactly once.
                handle.readabilityHandler = nil
                group.leave()
                return
            }

            box.append(data)
        }
    }

    private static func stopReading(_ pipes: Pipe...) {
        for pipe in pipes {
            pipe.fileHandleForReading.readabilityHandler = nil
        }
    }

    /// Output if the command worked, otherwise nil.
    static func output(_ arguments: [String], in projectPath: String, bookmarkData: Data?) -> String? {
        let result = run(arguments, in: projectPath, bookmarkData: bookmarkData)
        return result.succeeded ? result.output : nil
    }

    static func isRepository(_ projectPath: String, bookmarkData: Data?) -> Bool {
        output(["rev-parse", "--is-inside-work-tree"], in: projectPath, bookmarkData: bookmarkData)?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    }

    /// Whether Git knows who a commit here would be by. In the app's sandbox it can't read
    /// `~/.gitconfig`, and rather than fail it makes up an address from the Mac's name. This
    /// asks without letting it.
    static func hasIdentity(_ projectPath: String, bookmarkData: Data?) -> Bool {
        run(["-c", "user.useConfigOnly=true", "var", "GIT_AUTHOR_IDENT"], in: projectPath, bookmarkData: bookmarkData).succeeded
    }

    /// What's half finished here, like a merge, in words, or nil. Throwing changes away in the
    /// middle of one loses the other side's work: finishing it then records them as merged.
    static func operationInProgress(_ projectPath: String, bookmarkData: Data?) -> (name: String, abort: String)? {
        ProjectFileAccess.withSecurityScope(bookmarkData: bookmarkData) {
            let operations = [("MERGE_HEAD", "merge"), ("CHERRY_PICK_HEAD", "cherry-pick"), ("REVERT_HEAD", "revert")]

            for (head, name) in operations
            where run(["rev-parse", "--quiet", "--verify", head], in: projectPath, bookmarkData: nil).succeeded {
                return (name, "git \(name) --abort")
            }

            let folders = output(["rev-parse", "--git-path", "rebase-merge", "--git-path", "rebase-apply"], in: projectPath, bookmarkData: nil) ?? ""
            let isRebasing = folders.split(separator: "\n").contains {
                // Relative to the project, unless the repository is elsewhere.
                FileManager.default.fileExists(atPath: URL(filePath: String($0), relativeTo: URL(filePath: projectPath, directoryHint: .isDirectory)).path)
            }

            return isRebasing ? ("rebase", "git rebase --abort") : nil
        }
    }

    /// Whether anything in the project's folder is staged. `--quiet` answers with its exit code.
    static func hasStagedChanges(_ projectPath: String, bookmarkData: Data?) -> Bool {
        run(["diff", "--cached", "--quiet", "--", "."], in: projectPath, bookmarkData: bookmarkData).exitCode == 1
    }

    static func hasCommits(_ projectPath: String, bookmarkData: Data?) -> Bool {
        run(["rev-parse", "--verify", "--quiet", "HEAD"], in: projectPath, bookmarkData: bookmarkData).succeeded
    }

    /// Every uncommitted change to tracked files, staged or not. Returns nil outside a
    /// repository, and an empty string when there's nothing to show.
    ///
    /// - Parameter hasCommits: If the caller knows, which saves asking.
    static func workingTreeDiff(_ projectPath: String, bookmarkData: Data?, hasCommits: Bool? = nil) -> String? {
        // A new repository has no HEAD to compare with, so show what's staged instead.
        let target = hasCommits ?? self.hasCommits(projectPath, bookmarkData: bookmarkData) ? "HEAD" : "--cached"

        return output(
            ["diff", target, "--no-ext-diff", "--relative", "--", "."],
            in: projectPath,
            bookmarkData: bookmarkData
        )
    }

    /// A short summary of the repository for the system prompt, or nil outside a repository.
    static func promptSummary(_ projectPath: String, bookmarkData: Data?) -> String? {
        guard isRepository(projectPath, bookmarkData: bookmarkData) else {
            return nil
        }

        func trimmedOutput(_ arguments: [String]) -> String {
            (output(arguments, in: projectPath, bookmarkData: bookmarkData) ?? "")
                .trimmingCharacters(in: .newlines)
        }

        let branch = trimmedOutput(["branch", "--show-current"])
        let statusLines = trimmedOutput(["status", "--short", "--", "."])
            .split(separator: "\n", omittingEmptySubsequences: true)
        let log = trimmedOutput(["log", "--oneline", "-5"])
        let limit = 30

        var sections = ["Branch: \(branch.isEmpty ? "(detached HEAD)" : branch)"]

        if statusLines.isEmpty {
            sections.append("No uncommitted changes.")
        } else {
            var listing = statusLines.prefix(limit).joined(separator: "\n")

            if statusLines.count > limit {
                listing += "\n… and \(statusLines.count - limit) more"
            }

            sections.append("Uncommitted changes:\n\(listing)")
        }

        if !log.isEmpty {
            sections.append("Recent commits:\n\(log)")
        }

        return sections.joined(separator: "\n")
    }

    /// Collects a stream from another thread, keeping at most `limit` bytes. The reader keeps
    /// draining past the limit, or git would block on a full pipe.
    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private var data = Data()

        init(limit: Int) {
            self.limit = limit
        }

        var value: Data {
            lock.withLock { data }
        }

        func append(_ chunk: Data) {
            lock.withLock {
                let room = limit - data.count

                if room > 0 {
                    data.append(chunk.prefix(room))
                }
            }
        }
    }
}
