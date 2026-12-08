import Foundation

/// A command the agent started and left running, like a dev server or a watcher, as Claude
/// Code's background shells. The agent reads what it has printed when it needs to, and it
/// keeps running until it stops, the agent or the user stops it, or the app quits.
nonisolated final class BackgroundCommand: @unchecked Sendable, Identifiable {
    /// What the agent calls it: "bg1".
    let id: String
    let command: String
    let startedAt = Date()

    private let lock = NSLock()
    private var buffer = ""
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

            self?.append(String(decoding: data, as: UTF8.self))
        }

        process.terminationHandler = { [weak self] process in
            self?.ended(status: process.terminationStatus)
        }

        do {
            try process.run()
        } catch {
            if isAccessing {
                directory.stopAccessingSecurityScopedResource()
            }

            throw error
        }

        MCPProcesses.track(process.processIdentifier)

        lock.withLock {
            self.process = process
            accessedDirectory = isAccessing ? directory : nil
        }
    }

    /// Stops it and everything it started, as Control-C and then a hard stop would.
    func stop() {
        guard let pid = lock.withLock({ () -> pid_t? in
            guard let process, exitCode == nil else {
                return nil
            }

            wasStopped = true
            return process.processIdentifier
        }) else {
            return
        }

        Self.signal(pid, SIGTERM)

        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
            if self?.isRunning == true {
                Self.signal(pid, SIGKILL)
            }
        }
    }

    /// What it printed since the agent last looked, or all of it that's kept, and how it's
    /// doing.
    func read(onlyNew: Bool, limit: Int) -> String {
        lock.withLock {
            let total = dropped + buffer.count
            let from = onlyNew ? max(readUpTo, dropped) : dropped
            let available = String(buffer.suffix(total - from))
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

    private func append(_ text: String) {
        lock.withLock {
            buffer += text

            if buffer.count > Self.bufferLimit {
                let extra = buffer.count - Self.bufferLimit
                buffer.removeFirst(extra)
                dropped += extra
            }
        }

        onChange?()
    }

    private func ended(status: Int32) {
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

    /// The whole process group, so a server the shell started stops too.
    private static func signal(_ pid: pid_t, _ signal: Int32) {
        let group = getpgid(pid)

        if group == pid {
            kill(-pid, signal)
        } else {
            kill(pid, signal)
        }
    }
}
