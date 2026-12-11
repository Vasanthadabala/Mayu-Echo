import Foundation

nonisolated struct TerminalCommandResult: Sendable {
    enum Ending: Sendable, Equatable {
        case exited
        case timedOut
        case cancelled
    }

    let command: String
    let workingDirectoryPath: String
    let standardOutput: String
    let standardError: String
    let exitCode: Int32
    let duration: TimeInterval
    var ending: Ending = .exited

    var combinedOutput: String {
        let output = [standardOutput, standardError]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")

        return output.isEmpty ? "No output." : output
    }
}

/// Runs shell commands that can be stopped. Every command has a time limit, and stopping one
/// ends its whole process group, so nothing it started (like a dev server) is left running.
nonisolated struct TerminalCommandRunner: Sendable {
    static let defaultTimeout: TimeInterval = 120
    static let maximumTimeout: TimeInterval = 900

    /// - Parameter onOutput: Called on a background queue as output arrives.
    func run(
        command: String,
        workingDirectoryPath: String?,
        bookmarkData: Data?,
        timeout: TimeInterval = Self.defaultTimeout,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async -> TerminalCommandResult {
        let execution = TerminalExecution(onOutput: onOutput)
        let limit = min(max(timeout, 1), Self.maximumTimeout)

        return await withTaskCancellationHandler {
            await BlockingWork.run {
                execution.run(
                    command: command,
                    workingDirectoryPath: workingDirectoryPath,
                    bookmarkData: bookmarkData,
                    timeout: limit
                )
            }
        } onCancel: {
            execution.stop(.cancelled)
        }
    }
}

/// Runs work that waits, such as for a command to finish, on a thread of its own. Swift's
/// tasks share a thread for each core: a few builds waiting there for minutes would leave
/// nothing to stream replies or read files with.
nonisolated enum BlockingWork {
    static func run<T: Sendable>(
        qos: DispatchQoS.QoSClass = .userInitiated,
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: qos).async {
                continuation.resume(returning: work())
            }
        }
    }
}

/// Keeps the start and the end of a stream and drops the middle, so a command that prints
/// forever can't use up all memory. The end matters most: that's where build errors are.
nonisolated struct BoundedOutput: Sendable {
    static let headLimit = 64_000
    static let tailLimit = 192_000

    private var head = Data()
    private var tail = Data()
    private var droppedBytes = 0

    mutating func append(_ data: Data) {
        var remaining = data[...]

        if head.count < Self.headLimit {
            let taken = remaining.prefix(Self.headLimit - head.count)
            head.append(taken)
            remaining = remaining.dropFirst(taken.count)
        }

        guard !remaining.isEmpty else {
            return
        }

        tail.append(remaining)

        // Trim only once it's well over the limit, so a chatty command doesn't cause a copy
        // of the whole buffer on every read.
        if tail.count > Self.tailLimit * 2 {
            let excess = tail.count - Self.tailLimit
            tail = Data(tail.suffix(Self.tailLimit))
            droppedBytes += excess
        }
    }

    var text: String {
        // Lossy decoding on purpose: one stray byte shouldn't discard all the output.
        guard droppedBytes > 0 else {
            return String(decoding: head + tail, as: UTF8.self)
        }

        return String(decoding: head, as: UTF8.self)
            + "\n\n… [\(droppedBytes.formatted()) bytes of output omitted] …\n\n"
            + String(decoding: tail, as: UTF8.self)
    }
}

/// Decodes UTF-8 that arrives in chunks. A pipe can split a character between two reads, and
/// decoding each piece separately would show it as two "�", so an incomplete character at the
/// end of a chunk waits for the next one.
nonisolated struct UTF8ChunkDecoder: Sendable {
    private var pending = Data()

    mutating func decode(_ chunk: Data) -> String {
        var bytes = pending
        bytes.append(chunk)

        let completeCount = bytes.count - Self.incompleteSuffixLength(of: bytes)
        pending = Data(bytes.dropFirst(completeCount))
        return String(decoding: bytes.prefix(completeCount), as: UTF8.self)
    }

    /// Whatever is left at the end of the stream, decoded as best it can be.
    mutating func flush() -> String {
        defer { pending = Data() }
        return String(decoding: pending, as: UTF8.self)
    }

    /// How many bytes at the end start a character that isn't finished yet.
    private static func incompleteSuffixLength(of bytes: Data) -> Int {
        var start = bytes.endIndex

        // Step back over continuation bytes (10xxxxxx). A character has at most three.
        while start > bytes.startIndex, bytes.endIndex - start < 3, bytes[start - 1] & 0xC0 == 0x80 {
            start -= 1
        }

        guard start > bytes.startIndex else {
            return 0
        }

        let expectedLength: Int

        switch bytes[start - 1] {
        case 0xC0...0xDF: expectedLength = 2
        case 0xE0...0xEF: expectedLength = 3
        case 0xF0...0xF7: expectedLength = 4
        default: return 0 // ASCII, or not valid UTF-8 anyway.
        }

        let availableLength = bytes.endIndex - (start - 1)
        return availableLength < expectedLength ? availableLength : 0
    }
}

/// One running command. Reads, the timeout, and cancellation all happen on different
/// threads, so every piece of mutable state is guarded by `lock`.
private nonisolated final class TerminalExecution: @unchecked Sendable {
    private let lock = NSLock()
    private let onOutput: (@Sendable (String) -> Void)?
    private var output = BoundedOutput()
    private var errorOutput = BoundedOutput()
    private var outputDecoder = UTF8ChunkDecoder()
    private var errorDecoder = UTF8ChunkDecoder()
    private var processID: pid_t?
    private var requestedEnding: TerminalCommandResult.Ending?

    /// How long to keep reading after the shell exits. A background child (`server &`) can
    /// hold the pipe open forever, so waiting for end-of-file could hang.
    private static let drainGracePeriod: TimeInterval = 1
    /// How long a process gets to shut down cleanly before it is killed.
    private static let killGracePeriod: TimeInterval = 2

    init(onOutput: (@Sendable (String) -> Void)?) {
        self.onOutput = onOutput
    }

    /// Asks the command to end. Safe to call at any time: before it starts, twice, or after
    /// it has finished.
    func stop(_ ending: TerminalCommandResult.Ending) {
        let pid: pid_t? = lock.withLock {
            if requestedEnding == nil {
                requestedEnding = ending
            }

            return processID
        }

        guard let pid else {
            return
        }

        signalGroup(pid, SIGTERM)

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Self.killGracePeriod) { [self] in
            // Once the process is gone its ID can be reused by something unrelated, so only
            // follow up while this command is still the one running.
            let isStillRunning = lock.withLock { processID == pid }

            if isStillRunning {
                signalGroup(pid, SIGKILL)
            }
        }
    }

    func run(
        command: String,
        workingDirectoryPath: String?,
        bookmarkData: Data?,
        timeout: TimeInterval
    ) -> TerminalCommandResult {
        let startDate = Date()
        let directory = resolvedWorkingDirectory(
            workingDirectoryPath: workingDirectoryPath,
            bookmarkData: bookmarkData
        )
        let isAccessing = directory.startAccessingSecurityScopedResource()

        defer {
            if isAccessing {
                directory.stopAccessingSecurityScopedResource()
            }
        }

        func result(exitCode: Int32, launchError: String? = nil) -> TerminalCommandResult {
            let (standardOutput, standardError, ending) = lock.withLock {
                (output.text, errorOutput.text, requestedEnding ?? .exited)
            }

            return TerminalCommandResult(
                command: command,
                workingDirectoryPath: directory.path,
                standardOutput: standardOutput,
                standardError: launchError ?? standardError,
                exitCode: exitCode,
                duration: Date().timeIntervalSince(startDate),
                ending: ending
            )
        }

        // Cancelled before it even started.
        if lock.withLock({ requestedEnding != nil }) {
            return result(exitCode: -1)
        }

        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        let exited = DispatchSemaphore(value: 0)
        let drained = DispatchGroup()

        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", DeveloperToolPaths.shellPrelude + command]
        process.environment = DeveloperToolPaths.environment()
        process.currentDirectoryURL = directory
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        // Without this, a command that asks a question would wait forever for an answer.
        process.standardInput = FileHandle.nullDevice
        process.terminationHandler = { _ in exited.signal() }

        read(outputPipe, isError: false, group: drained)
        read(errorPipe, isError: true, group: drained)

        do {
            try process.run()
        } catch {
            stopReading(outputPipe, errorPipe)
            return result(exitCode: -1, launchError: error.localizedDescription)
        }

        let pid = process.processIdentifier
        let wasStoppedDuringLaunch = lock.withLock {
            processID = pid
            return requestedEnding != nil
        }

        // A stop that arrived while launching had no process to signal yet.
        if wasStoppedDuringLaunch {
            stop(.cancelled)
        }

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            stop(.timedOut)
            exited.wait()
        }

        let wasStopped = lock.withLock { requestedEnding != nil }

        // The shell can exit on SIGTERM while something it started ignores it. Kill whatever
        // is left in the group before giving up the process ID.
        if wasStopped {
            signalGroup(pid, SIGKILL)
        } else if kill(-pid, 0) == 0 {
            // The shell finished, but something it started in the background (`server &`) is
            // still in its group. Nothing else would ever stop it, so end it now. The group's
            // ID can't be reused while anything is still in it.
            endLeftoverGroup(pid)
        }

        lock.withLock { processID = nil }

        _ = drained.wait(timeout: .now() + Self.drainGracePeriod)
        stopReading(outputPipe, errorPipe)

        return result(exitCode: process.terminationStatus)
    }

    private func read(_ pipe: Pipe, isError: Bool, group: DispatchGroup) {
        group.enter()

        pipe.fileHandleForReading.readabilityHandler = { [self] handle in
            let data = handle.availableData

            guard !data.isEmpty else {
                // End of file. Clearing the handler stops it from firing again, so the
                // group is left exactly once.
                handle.readabilityHandler = nil

                let rest = lock.withLock { isError ? errorDecoder.flush() : outputDecoder.flush() }

                if !rest.isEmpty {
                    onOutput?(rest)
                }

                group.leave()
                return
            }

            let text: String? = lock.withLock {
                if isError {
                    errorOutput.append(data)
                } else {
                    output.append(data)
                }

                guard onOutput != nil else {
                    return nil
                }

                return isError ? errorDecoder.decode(data) : outputDecoder.decode(data)
            }

            if let text, !text.isEmpty {
                onOutput?(text)
            }
        }
    }

    /// Ends a process group whose shell has already exited: politely first, then by force if
    /// it's still there after the grace period.
    private func endLeftoverGroup(_ group: pid_t) {
        kill(-group, SIGTERM)

        let deadline = Date().addingTimeInterval(Self.killGracePeriod)

        while kill(-group, 0) == 0, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }

        if kill(-group, 0) == 0 {
            kill(-group, SIGKILL)
        }
    }

    private func stopReading(_ pipes: Pipe...) {
        for pipe in pipes {
            pipe.fileHandleForReading.readabilityHandler = nil
        }
    }

    /// `Process` makes each child the leader of its own process group, so a negative ID
    /// reaches everything the command started. If that ever isn't the case, signal only the
    /// child: a wrong group could be the app's own.
    private func signalGroup(_ pid: pid_t, _ signal: Int32) {
        let group = getpgid(pid)

        if group == pid || (group == -1 && kill(-pid, 0) == 0) {
            kill(-pid, signal)
        } else if group != -1 {
            kill(pid, signal)
        }
    }
}

nonisolated func resolvedWorkingDirectory(
    workingDirectoryPath: String?,
    bookmarkData: Data?
) -> URL {
    if let bookmarkData {
        var isStale = false
        if let url = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            return url
        }
    }

    if let workingDirectoryPath {
        return URL(fileURLWithPath: workingDirectoryPath, isDirectory: true)
    }

    return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
}
