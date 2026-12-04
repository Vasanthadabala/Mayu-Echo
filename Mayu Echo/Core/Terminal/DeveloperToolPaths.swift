import Foundation

/// Finds real developer tools for a sandboxed app.
///
/// `/usr/bin/git`, `/usr/bin/swift`, `/usr/bin/make`, and others are small stubs that ask
/// `xcrun` for the real tool, and `xcrun` refuses to run inside the App Sandbox. Calling the
/// real tools directly works, so they go ahead of the stubs on the PATH.
nonisolated enum DeveloperToolPaths {
    private static let toolPathVariable = "MAYU_TOOL_PATH"

    static let isSandboxed = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil

    /// Homebrew comes first so tools the user chose to install win over Xcode's copies.
    static let directories: [String] = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/Applications/Xcode.app/Contents/Developer/usr/bin",
        "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin",
        "/Library/Developer/CommandLineTools/usr/bin"
    ].filter { FileManager.default.fileExists(atPath: $0) }

    /// Runs ahead of each command. It has to be part of the command, not just the
    /// environment, because a login shell rebuilds PATH and puts `/usr/bin` first again.
    static var shellPrelude: String {
        isSandboxed && !directories.isEmpty
            ? "export PATH=\"$\(toolPathVariable):$PATH\"\n"
            : ""
    }

    static func environment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment[toolPathVariable] = directories.joined(separator: ":")
        // Fail instead of waiting for a password or editor that can never appear.
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_EDITOR"] = "true"
        // Plain output: colour codes and pagers are noise for the model and the UI.
        environment["TERM"] = "dumb"
        environment["NO_COLOR"] = "1"
        environment["PAGER"] = "cat"
        environment["GIT_PAGER"] = "cat"
        return environment
    }

    /// The git to run directly, or nil if this Mac doesn't have one we can use.
    static let gitExecutable: URL? = {
        let candidates = directories.map { $0 + "/git" } + (isSandboxed ? [] : ["/usr/bin/git"])

        return candidates
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }()
}
