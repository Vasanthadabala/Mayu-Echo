import Foundation

/// A tool an MCP server offers.
nonisolated struct MCPTool: Hashable, Sendable {
    let name: String
    let description: String
    /// Its arguments' JSON Schema, as JSON text.
    let inputSchemaJSON: String
    /// The server says it only reads, through the tool's `readOnlyHint`.
    let isReadOnly: Bool
}

nonisolated enum MCPError: LocalizedError, Equatable {
    case couldNotStart(String)
    /// The program ended, with the end of what it wrote to its error output.
    case ended(String)
    case timedOut(String)
    /// The server answered with an error.
    case server(String)
    case badResponse
    case http(Int, String)
    /// The server forgot the session, so it has to start again.
    case sessionExpired

    var errorDescription: String? {
        switch self {
        case .couldNotStart(let reason):
            return "Couldn’t start it: \(reason)"
        case .ended(let output):
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? "It stopped running." : "It stopped running: \(detail)"
        case .timedOut(let what):
            return "It didn’t answer in time (\(what))."
        case .server(let message):
            return message
        case .badResponse:
            return "Its answer couldn’t be read."
        case .http(let status, let body):
            let detail = body.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? "It answered with HTTP \(status)." : "It answered with HTTP \(status): \(detail.prefix(300))"
        case .sessionExpired:
            return "The server ended the session."
        }
    }
}

/// A connection to one MCP server, over JSON-RPC.
///
/// A program on this Mac talks over its standard input and output, one JSON message to a
/// line. A server at an address takes each message as an HTTP POST, and answers with JSON or
/// with a stream of events (MCP's Streamable HTTP).
actor MCPConnection {
    nonisolated let config: MCPServerConfig
    nonisolated let secrets: MCPServerSecrets

    private(set) var tools: [MCPTool] = []
    private var isReady = false
    private var nextID = 1
    private var protocolVersion = MCPConnection.latestProtocolVersion

    // A program.
    private var process: Process?
    private var input: FileHandle?
    private var readTask: Task<Void, Never>?
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    /// The end of what the program wrote to its error output, to explain why it stopped.
    private var errorTail = ""

    // A server at an address.
    private var sessionID: String?
    private let urlSession = URLSession(configuration: .ephemeral)

    static let latestProtocolVersion = "2025-06-18"
    static let connectTimeout: TimeInterval = 30
    private static let callTimeout: TimeInterval = 300

    /// The start under way, so callers at the same moment share it instead of each
    /// initializing the server.
    private var startTask: Task<Void, Never>?
    /// Which start that is, so a late word from one that was stopped isn't taken for this one's.
    private var startNumber = 0
    private var startWaiters: [Int: CheckedContinuation<Void, Error>] = [:]
    private var nextWaiterID = 1

    init(config: MCPServerConfig, secrets: MCPServerSecrets) {
        self.config = config
        self.secrets = secrets
    }

    deinit {
        urlSession.invalidateAndCancel()
    }

    // MARK: - Using it

    /// Whether it's still connecting, perhaps for someone who has stopped waiting.
    var isStarting: Bool {
        startTask != nil
    }

    /// Connects and reads the server's tools, unless that's done already.
    ///
    /// Stop, or the limit, ends the wait but not the start. Another chat may be waiting for it
    /// too, and a server that takes a while the first time, like one `npx` has to download, is
    /// then ready for the next message. Started again each time, it never would be.
    func start(waitingAtMost limit: TimeInterval = MCPConnection.connectTimeout * 2) async throws {
        guard !isReady else {
            return
        }

        if startTask == nil {
            startNumber += 1
            let number = startNumber

            startTask = Task { [weak self] in
                do {
                    try await self?.connect()
                    await self?.finishStart(number, with: .success(()))
                } catch {
                    await self?.finishStart(number, with: .failure(error))
                }
            }
        }

        let id = nextWaiterID
        nextWaiterID += 1

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                startWaiters[id] = continuation

                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(limit))
                    await self?.stopWaiting(id, because: MCPError.timedOut("connecting"))
                }
            }
        } onCancel: {
            Task { await self.stopWaiting(id, because: CancellationError()) }
        }
    }

    private func finishStart(_ number: Int, with result: Result<Void, Error>) {
        // Stopped meanwhile, which has already told everyone.
        guard number == startNumber, startTask != nil else {
            return
        }

        startTask = nil
        endStartWaits(with: result)
    }

    private func endStartWaits(with result: Result<Void, Error>) {
        let waiting = startWaiters
        startWaiters = [:]
        waiting.values.forEach { $0.resume(with: result) }
    }

    private func stopWaiting(_ id: Int, because error: Error) {
        startWaiters.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func connect() async throws {
        if config.transport == .stdio, process == nil {
            try launch()
        }

        let result = try await request("initialize", params: [
            "protocolVersion": Self.latestProtocolVersion,
            "capabilities": [String: Any](),
            "clientInfo": ["name": "Mayu Echo", "version": "1.0"]
        ], timeout: Self.connectTimeout)

        if let version = result["protocolVersion"] as? String {
            protocolVersion = version
        }

        try await notify("notifications/initialized")
        tools = try await listTools()
        isReady = true
    }

    /// Runs one of the server's tools and returns what it said, as text for the model.
    func callTool(named name: String, argumentsJSON: String) async throws -> String {
        let arguments = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] ?? [:]

        do {
            try await start()
            let result = try await request("tools/call", params: ["name": name, "arguments": arguments], timeout: Self.callTimeout)
            return MCPToolResult.text(from: result)
        } catch MCPError.sessionExpired {
            // Once more, in a new session.
            isReady = false
            sessionID = nil
            try await start()
            let result = try await request("tools/call", params: ["name": name, "arguments": arguments], timeout: Self.callTimeout)
            return MCPToolResult.text(from: result)
        }
    }

    /// Stops the program, if there is one, and forgets the session.
    func stop() {
        readTask?.cancel()
        readTask = nil
        startTask?.cancel()
        startTask = nil
        stopReading(process)

        if let process, process.isRunning {
            let pid = process.processIdentifier
            // Everything it started too, and for good if it doesn't listen, as a command left
            // running in the background is stopped. It's remembered until then, so quitting in
            // the meantime still stops it.
            let target = MCPProcesses.target(for: pid)
            kill(target, SIGTERM)

            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if kill(target, 0) == 0 {
                    kill(target, SIGKILL)
                }

                MCPProcesses.forget(pid)
            }
        }

        process = nil
        input = nil
        isReady = false
        sessionID = nil
        failPending(MCPError.ended(errorTail))
        endStartWaits(with: .failure(MCPError.ended(errorTail)))
    }

    private func stopReading(_ process: Process?) {
        for pipe in [process?.standardOutput, process?.standardError] {
            (pipe as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        }
    }

    // MARK: - Messages

    private func listTools() async throws -> [MCPTool] {
        var tools: [MCPTool] = []
        var cursor: String?

        // A server pages a long list. Ten pages is plenty.
        for _ in 0..<10 {
            let params: [String: Any] = cursor.map { ["cursor": $0] } ?? [:]
            let result = try await request("tools/list", params: params, timeout: Self.connectTimeout)

            for item in result["tools"] as? [[String: Any]] ?? [] {
                guard let name = item["name"] as? String, !name.isEmpty else {
                    continue
                }

                let schema = item["inputSchema"] as? [String: Any] ?? ["type": "object"]
                let schemaJSON = (try? JSONSerialization.data(withJSONObject: schema)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                let annotations = item["annotations"] as? [String: Any] ?? [:]
                let title = (item["title"] ?? annotations["title"]) as? String
                let description = (item["description"] as? String) ?? title ?? ""

                tools.append(MCPTool(
                    name: name,
                    description: description,
                    inputSchemaJSON: schemaJSON,
                    isReadOnly: annotations["readOnlyHint"] as? Bool ?? false
                ))
            }

            guard let next = result["nextCursor"] as? String, !next.isEmpty else {
                break
            }

            cursor = next
        }

        return tools
    }

    /// Sends a request and returns its result.
    private func request(_ method: String, params: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        let id = nextID
        nextID += 1

        let message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        let data = try JSONSerialization.data(withJSONObject: message)

        let response: Data

        switch config.transport {
        case .stdio:
            response = try await sendToProgram(data, id: id, timeout: timeout, method: method)
        case .http:
            response = try await post(data, expectingID: id, timeout: timeout)
        }

        guard let object = (try? JSONSerialization.jsonObject(with: response)) as? [String: Any] else {
            throw MCPError.badResponse
        }

        if let error = object["error"] as? [String: Any] {
            throw MCPError.server((error["message"] as? String) ?? "The server reported an error.")
        }

        return object["result"] as? [String: Any] ?? [:]
    }

    private func notify(_ method: String) async throws {
        let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": method])

        switch config.transport {
        case .stdio:
            try write(data)
        case .http:
            _ = try await post(data, expectingID: nil, timeout: Self.connectTimeout)
        }
    }

    // MARK: - A program

    private func launch() throws {
        let command = config.command.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !command.isEmpty else {
            throw MCPError.couldNotStart("there’s no command to run.")
        }

        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()

        // A login shell finds `npx`, `uvx` and the like as Terminal would, and `exec` hands
        // over to the server, so stopping the process stops the server.
        let commandLine = ([command] + config.arguments).map(Self.shellQuoted).joined(separator: " ")
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", DeveloperToolPaths.shellPrelude + "exec " + commandLine]
        process.environment = DeveloperToolPaths.environment().merging(secrets.environment) { _, new in new }
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData

            // At the end it's called again and again with nothing, until it's removed: once
            // the server stopped, it kept a core busy.
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }

            let text = String(decoding: data, as: UTF8.self)
            Task { await self?.noteError(text) }
        }

        process.terminationHandler = { [weak self] ended in
            let id = ended.processIdentifier
            Task { await self?.programEnded(processID: id) }
        }

        do {
            try process.run()
        } catch {
            throw MCPError.couldNotStart(error.localizedDescription)
        }

        MCPProcesses.track(process.processIdentifier)
        self.process = process
        input = stdin.fileHandleForWriting
        // Writing to a server that has just stopped fails, and the error is handled. Without
        // this, the system ends the whole app instead.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        // Not `FileHandle.bytes`: all of its reads in the app wait in one line, so a server with
        // nothing to say kept the others from being heard.
        let (messages, feed) = AsyncStream.makeStream(of: Data.self)
        let lines = LineSplitter()

        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData

            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                lines.remainder().map { _ = feed.yield($0) }
                feed.finish()
                return
            }

            lines.adding(data).forEach { feed.yield($0) }
        }

        let id = process.processIdentifier
        readTask = Task { [weak self] in
            for await message in messages {
                await self?.received(message)
            }

            await self?.programEnded(processID: id)
        }
    }

    private func sendToProgram(_ data: Data, id: Int, timeout: TimeInterval, method: String) async throws -> Data {
        try Task.checkCancellation()
        try write(data)

        // Stop doesn't wait for the server to answer, or for the time to run out.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation

                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(timeout))
                    await self?.fail(id, with: MCPError.timedOut(method))
                }
            }
        } onCancel: {
            Task { await self.fail(id, with: CancellationError()) }
        }
    }

    private func write(_ data: Data) throws {
        guard let input else {
            throw MCPError.ended(errorTail)
        }

        do {
            try input.write(contentsOf: data + Data("\n".utf8))
        } catch {
            throw MCPError.ended(errorTail)
        }
    }

    private func received(_ data: Data) {
        // Some servers log to their output too. Anything that isn't a message is skipped.
        guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }

        if let method = message["method"] as? String {
            if method == "notifications/tools/list_changed" {
                // Read the list again before the next turn.
                isReady = false
            } else if let id = message["id"] {
                answerServerRequest(method: method, id: id)
            }

            return
        }

        guard let id = (message["id"] as? Int) ?? (message["id"] as? String).flatMap(Int.init),
              let continuation = pending.removeValue(forKey: id) else {
            return
        }

        continuation.resume(returning: data)
    }

    /// The app asks nothing of a server beyond tools, so it only answers pings.
    private func answerServerRequest(method: String, id: Any) {
        let reply: [String: Any] = method == "ping"
            ? ["jsonrpc": "2.0", "id": id, "result": [String: Any]()]
            : ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Mayu Echo doesn’t support \(method)."]]

        if let data = try? JSONSerialization.data(withJSONObject: reply) {
            try? write(data)
        }
    }

    private func noteError(_ text: String) {
        errorTail = String((errorTail + text).suffix(600))
    }

    /// The program `processID` ended. A late word about one that's been replaced is ignored,
    /// so it doesn't end the new one's requests.
    private func programEnded(processID: Int32) {
        guard let ended = process, ended.processIdentifier == processID else {
            return
        }

        stopReading(ended)
        MCPProcesses.forget(processID)

        process = nil
        input = nil
        isReady = false
        failPending(MCPError.ended(errorTail))
    }

    private func fail(_ id: Int, with error: Error) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func failPending(_ error: Error) {
        let waiting = pending
        pending = [:]
        waiting.values.forEach { $0.resume(throwing: error) }
    }

    nonisolated static func shellQuoted(_ word: String) -> String {
        guard !word.isEmpty else {
            return "''"
        }

        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "@%+=:,./-_"))
        return word.unicodeScalars.allSatisfy(safe.contains) ? word : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - A server at an address

    /// Sends one message. A request's answer comes back as JSON, or in a stream of events
    /// that ends with it. A notification is just accepted.
    private func post(_ data: Data, expectingID id: Int?, timeout: TimeInterval) async throws -> Data {
        guard let url = URL(string: config.url.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            throw MCPError.couldNotStart("the address isn’t an http or https URL.")
        }

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")

        if let sessionID {
            request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }

        if isReady || id == nil {
            request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        }

        for (name, value) in secrets.headers {
            request.setValue(value, forHTTPHeaderField: name)
        }

        let (bytes, response) = try await urlSession.bytes(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw MCPError.badResponse
        }

        if let session = http.value(forHTTPHeaderField: "Mcp-Session-Id") {
            sessionID = session
        }

        if http.statusCode == 404, sessionID != nil {
            throw MCPError.sessionExpired
        }

        guard (200..<300).contains(http.statusCode) else {
            var body = ""

            for try await line in bytes.eventStreamLines where body.count < 2_000 {
                body += line + "\n"
            }

            throw MCPError.http(http.statusCode, body)
        }

        guard let id else {
            return Data()
        }

        let type = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""

        if type.contains("text/event-stream") {
            var eventData = ""

            for try await line in bytes.eventStreamLines {
                guard line.hasPrefix("data:") else {
                    continue
                }

                eventData = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)

                if MCPToolResult.isResponse(Data(eventData.utf8), to: id) {
                    return Data(eventData.utf8)
                }
            }

            throw MCPError.badResponse
        }

        var body = Data()

        for try await byte in bytes {
            body.append(byte)
        }

        return body
    }
}

/// Splits a program's output into lines as it arrives. Used from one thread at a time.
nonisolated final class LineSplitter: @unchecked Sendable {
    /// The start of a line whose end hasn't arrived.
    private var partial = Data()

    /// The lines that `data` finishes, without the empty ones.
    func adding(_ data: Data) -> [Data] {
        var lines: [Data] = []
        var rest = data[...]

        while let end = rest.firstIndex(of: 0x0A) {
            partial.append(rest[..<end])
            rest = rest[rest.index(after: end)...]

            if !partial.isEmpty {
                lines.append(partial)
                partial = Data()
            }
        }

        partial.append(rest)
        return lines
    }

    /// A last line that wasn't ended.
    func remainder() -> Data? {
        defer { partial = Data() }
        return partial.isEmpty ? nil : partial
    }
}

/// Turning what a tool returned into text for the model.
nonisolated enum MCPToolResult {
    /// Text parts as they are, other parts described, and the server's error marked as one.
    static func text(from result: [String: Any]) -> String {
        var parts: [String] = []

        for item in result["content"] as? [[String: Any]] ?? [] {
            switch item["type"] as? String {
            case "text":
                if let text = item["text"] as? String {
                    parts.append(text)
                }
            case "image", "audio":
                let kind = item["type"] as? String ?? "file"
                let type = item["mimeType"] as? String ?? kind
                parts.append("[The tool returned \(kind == "image" ? "an image" : "audio") (\(type)), which isn’t shown here.]")
            case "resource":
                let resource = item["resource"] as? [String: Any] ?? [:]
                if let text = resource["text"] as? String {
                    parts.append(text)
                } else if let uri = resource["uri"] as? String {
                    parts.append("[Resource: \(uri)]")
                }
            case "resource_link":
                let name = item["name"] as? String ?? "link"
                parts.append("[\(name): \(item["uri"] as? String ?? "")]")
            default:
                break
            }
        }

        if parts.isEmpty, let structured = result["structuredContent"],
           let data = try? JSONSerialization.data(withJSONObject: structured, options: [.sortedKeys]) {
            parts.append(String(decoding: data, as: UTF8.self))
        }

        let text = parts.joined(separator: "\n\n")
        let body = text.isEmpty ? "(The tool returned nothing.)" : text
        return result["isError"] as? Bool == true ? "Error: " + body : body
    }

    static func isResponse(_ data: Data, to id: Int) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["result"] != nil || object["error"] != nil else {
            return false
        }

        return (object["id"] as? Int) == id || (object["id"] as? String) == String(id)
    }
}

/// The servers the app started, so they're stopped when it quits. A program whose parent
/// quits keeps running otherwise.
nonisolated enum MCPProcesses {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var identifiers: Set<Int32> = []
    nonisolated(unsafe) private static var observer: NSObjectProtocol?

    static func track(_ identifier: Int32) {
        lock.withLock {
            identifiers.insert(identifier)

            if observer == nil {
                observer = NotificationCenter.default.addObserver(
                    forName: NSNotification.Name("NSApplicationWillTerminateNotification"),
                    object: nil,
                    queue: nil
                ) { _ in
                    MCPProcesses.stopAll()
                }
            }
        }
    }

    static func forget(_ identifier: Int32) {
        _ = lock.withLock {
            identifiers.remove(identifier)
        }
    }

    static func stopAll() {
        let running = lock.withLock { identifiers }

        for identifier in running {
            // A server started by a script, or one with a reloader, would otherwise outlive
            // the app and keep its port.
            kill(target(for: identifier), SIGTERM)
        }
    }

    /// What to signal to reach a process and everything it started: its group, when it leads
    /// one. The group can outlive its leader, as when a shell starts a server with `&`.
    static func target(for identifier: pid_t) -> pid_t {
        let group = getpgid(identifier)
        return group == identifier || (group == -1 && kill(-identifier, 0) == 0) ? -identifier : identifier
    }
}
