import Foundation

/// A command the agent started and left running, like a dev server or a watcher. The agent
/// reads what it has printed when it needs to, and it
/// keeps running until it stops, the agent or the user stops it, or the app quits.
nonisolated final class BackgroundCommand: @unchecked Sendable, Identifiable {
    /// What the agent calls it: "bg1".
    let id: String
    let command: String
    let startedAt = Date()

    private let lock = NSLock()
    private var buffer = ""
    /// `buffer.count`, kept as output arrives. Counting the buffer each time walked all of
    /// it for every chunk a busy server printed.
    private var bufferCount = 0
    /// A character split between two reads waits here for its other half.
    private var decoder = UTF8ChunkDecoder()
    /// Characters dropped from the start of the buffer to keep it small.
    private var dropped = 0
    /// How much of the output the agent has already read.
    private var readUpTo = 0
    private var exitCode: Int32?
    private var endedAt: Date?
    private var process: Process?
    private var accessedDirectory: URL?
    private var wasStopped = false

    /// Called on a background queue when there's new output, or it stops.
    var onChange: (@Sendable () -> Void)?

    /// Kept from the end of the output. A server can print for hours.
    static let bufferLimit = 200_000

    init(id: String, command: String) {
        self.id = id
        self.command = command
    }

    /// It can go away before the command has ended, when its chat is closed just after stopping
    /// it. `finish` doesn't run then, and the access to the folder was never given back.
    deinit {
        accessedDirectory?.stopAccessingSecurityScopedResource()
    }

    var isRunning: Bool {
        lock.withLock { process != nil && exitCode == nil }
    }

    /// Its state, for the Background tasks panel.
    var snapshot: Snapshot {
        lock.withLock {
            Snapshot(
                id: id,
                command: command,
                startedAt: startedAt,
                endedAt: endedAt,
                exitCode: exitCode,
                wasStopped: wasStopped,
                outputTail: String(buffer.suffix(4_000))
            )
        }
    }

    struct Snapshot: Equatable, Sendable, Identifiable {
        let id: String
        let command: String
        let startedAt: Date
        let endedAt: Date?
        let exitCode: Int32?
        let wasStopped: Bool
        let outputTail: String

        var isRunning: Bool {
            endedAt == nil
        }
    }

    func start(workingDirectoryPath: String?, bookmarkData: Data?) throws {
        let directory = resolvedWorkingDirectory(workingDirectoryPath: workingDirectoryPath, bookmarkData: bookmarkData)
        let isAccessing = directory.startAccessingSecurityScopedResource()
        let process = Process()
        let output = Pipe()

        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", DeveloperToolPaths.shellPrelude + command]
        process.environment = DeveloperToolPaths.environment()
        process.currentDirectoryURL = directory
        // Output and errors together, in the order they happen, as a terminal shows them.
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice

        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData

            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }

            self?.receive(data)
        }

        process.terminationHandler = { [weak self] process in
            self?.ended(status: process.terminationStatus)
        }

        do {
            // Under the lock, so a command that ends at once isn't seen ending before it's
            // known to have started.
            try lock.withLock {
                try process.run()
                MCPProcesses.track(process.processIdentifier)
                self.process = process
                accessedDirectory = isAccessing ? directory : nil
            }
        } catch {
            if isAccessing {
                directory.stopAccessingSecurityScopedResource()
            }

            throw error
        }
    }

    /// Stops it and everything it started, as Control-C and then a hard stop would.
    ///
    /// - Returns: False if it had already ended.
    @discardableResult
    func stop() -> Bool {
        guard let pid = lock.withLock({ () -> pid_t? in
            guard let process, exitCode == nil else {
                return nil
            }

            wasStopped = true
            return process.processIdentifier
        }) else {
            return false
        }

        // Asked while there's still something there to ask about.
        let target = MCPProcesses.target(for: pid)
        kill(target, SIGTERM)

        // Doesn't depend on this object: the chat may be deleted, or its window closed, right
        // after stopping. And it looks at the whole group, because the shell can exit on the
        // first signal while a server it started ignores it.
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if kill(target, 0) == 0 {
                kill(target, SIGKILL)
            }

            MCPProcesses.forget(pid)
        }

        return true
    }

    /// What it printed since the agent last looked, or all of it that's kept, and how it's
    /// doing.
    func read(onlyNew: Bool, limit: Int) -> String {
        lock.withLock {
            let total = dropped + bufferCount
            let from = onlyNew ? max(readUpTo, dropped) : dropped
            let available = String(buffer.suffix(max(0, total - from)))
            readUpTo = total

            let shown = available.count > limit
                ? "… [\((available.count - limit).formatted()) earlier characters not shown]\n" + String(available.suffix(limit))
                : available
            let output = shown.isEmpty ? (onlyNew ? "(No new output.)" : "(No output yet.)") : shown

            return "\(statusLine)\n\n\(output)"
        }
    }

    /// Must be called with the lock held.
    private var statusLine: String {
        let duration = ElapsedTime.text(from: startedAt, to: endedAt ?? Date())

        if let exitCode {
            return wasStopped
                ? "\(id) was stopped after \(duration)."
                : "\(id) exited with code \(exitCode) after \(duration)."
        }

        return "\(id) is still running (\(duration))."
    }

    private func receive(_ data: Data) {
        lock.withLock {
            let text = decoder.decode(data)
            buffer += text
            bufferCount += text.count

            // Trimmed in batches, so the front of the buffer isn't moved for every chunk.
            if bufferCount > Self.bufferLimit + Self.bufferLimit / 4 {
                let extra = bufferCount - Self.bufferLimit
                buffer.removeFirst(min(extra, buffer.count))
                dropped += extra
                // Exact again: characters can join across chunks, like "\r" and "\n".
                bufferCount = buffer.count
            }
        }

        onChange?()
    }

    /// The shell ended. With a command like `npm run dev &` the server it started is still
    /// running, so this carries on until that's gone too. Otherwise nothing could stop it, and
    /// it would keep its port after the app quit.
    private func ended(status: Int32) {
        guard let pid = lock.withLock({ process?.processIdentifier }), kill(-pid, 0) == 0 else {
            finish(status: status)
            return
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.ended(status: status)
        }
    }

    private func finish(status: Int32) {
        let directory = lock.withLock { () -> URL? in
            exitCode = status
            endedAt = Date()
            defer { accessedDirectory = nil }

            if let process {
                MCPProcesses.forget(process.processIdentifier)
            }

            return accessedDirectory
        }

        directory?.stopAccessingSecurityScopedResource()
        onChange?()
    }
}
