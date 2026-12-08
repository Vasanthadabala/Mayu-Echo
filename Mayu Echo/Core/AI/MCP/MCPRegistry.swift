import Foundation

/// A tool from outside the app, like one an MCP server offers, as the model is told of it.
nonisolated struct ExternalToolSpec: Hashable, Sendable {
    /// What the model calls it: `mcp__server__tool`, at most 64 letters, digits, `_` and `-`.
    let name: String
    let description: String
    /// Its arguments' JSON Schema, as JSON text.
    let inputSchemaJSON: String
    /// The server says it only reads. Ask and Plan offer only these, and they run without asking.
    let isReadOnly: Bool
    let serverID: String
    let serverName: String
    /// Its name on the server.
    let toolName: String

    static let namePrefix = "mcp__"

    static func isExternal(_ name: String) -> Bool {
        name.hasPrefix(namePrefix)
    }

    /// In the shape the tool schemas use, with `parameters`.
    var schema: [String: Any] {
        var parameters = (try? JSONSerialization.jsonObject(with: Data(inputSchemaJSON.utf8))) as? [String: Any] ?? [:]
        // Some providers turn down a schema that names its own dialect.
        parameters.removeValue(forKey: "$schema")

        if parameters["type"] == nil {
            parameters["type"] = "object"
        }

        if parameters["properties"] == nil {
            parameters["properties"] = [String: Any]()
        }

        return ["name": name, "description": description, "parameters": parameters]
    }

    /// For models that are told about tools in their instructions, not through the API.
    var textDescription: String {
        "\(description) Arguments (JSON Schema): \(inputSchemaJSON)"
    }
}

/// How a server is doing, for Settings.
nonisolated enum MCPServerStatus: Equatable, Sendable {
    case off
    case connecting
    case ready(toolCount: Int)
    case failed(String)
}

/// The connections to the user's MCP servers, shared by every chat. Programs are started the
/// first time their tools are needed, and kept running until their settings change or the
/// app quits.
actor MCPRegistry {
    static let shared = MCPRegistry()

    private var connections: [String: MCPConnection] = [:]
    private var statuses: [String: MCPServerStatus] = [:]

    /// Enough for any one turn. More would crowd out the conversation.
    static let maximumTools = 60
    private static let toolsTimeout: TimeInterval = 15

    /// The tools of every server that's on, connecting to any that aren't yet. A server that
    /// doesn't answer in time is left out of this turn, and tried again next time.
    func tools() async -> [ExternalToolSpec] {
        let servers = MCPServerStore.all().filter(\.isEnabled)
        syncConnections(with: servers)

        let results = await withTaskGroup(of: (MCPServerConfig, Result<[MCPTool], Error>).self) { group in
            for server in servers {
                guard let connection = connections[server.id] else {
                    continue
                }

                group.addTask {
                    do {
                        try await Self.withTimeout(Self.toolsTimeout, "connecting") {
                            try await connection.start()
                        }

                        return (server, .success(await connection.tools))
                    } catch {
                        return (server, .failure(error))
                    }
                }
            }

            var collected: [(MCPServerConfig, Result<[MCPTool], Error>)] = []

            for await result in group {
                collected.append(result)
            }

            return collected
        }

        var specs: [ExternalToolSpec] = []
        var usedNames: Set<String> = []

        for (server, result) in results.sorted(by: { $0.0.name.localizedCaseInsensitiveCompare($1.0.name) == .orderedAscending }) {
            switch result {
            case .success(let tools):
                statuses[server.id] = .ready(toolCount: tools.count)

                for tool in tools where specs.count < Self.maximumTools {
                    let name = Self.uniqueName(server.toolPrefix + Self.slug(tool.name), in: &usedNames)
                    specs.append(ExternalToolSpec(
                        name: name,
                        description: "[\(server.name)] " + String(tool.description.prefix(1_000)),
                        inputSchemaJSON: tool.inputSchemaJSON,
                        isReadOnly: tool.isReadOnly,
                        serverID: server.id,
                        serverName: server.name,
                        toolName: tool.name
                    ))
                }
            case .failure(let error):
                statuses[server.id] = .failed(error.localizedDescription)
                // Start afresh next time.
                await connections[server.id]?.stop()
                connections[server.id] = nil
            }
        }

        return specs
    }

    /// Runs a tool. Failures come back as text for the model, starting with "Error:".
    func call(_ spec: ExternalToolSpec, argumentsJSON: String) async -> String {
        let servers = MCPServerStore.all()

        guard let server = servers.first(where: { $0.id == spec.serverID }), server.isEnabled else {
            return "Error: the MCP server “\(spec.serverName)” was turned off or removed."
        }

        syncConnections(with: servers.filter(\.isEnabled))

        guard let connection = connections[server.id] else {
            return "Error: the MCP server “\(spec.serverName)” isn’t connected."
        }

        do {
            return try await connection.callTool(named: spec.toolName, argumentsJSON: argumentsJSON)
        } catch {
            statuses[server.id] = .failed(error.localizedDescription)
            return "Error: \(spec.serverName) couldn’t run \(spec.toolName): \(error.localizedDescription)"
        }
    }

    /// Connects to a server, as Settings › MCP servers does to check it, and keeps the
    /// connection if it works.
    func check(_ server: MCPServerConfig) async -> MCPServerStatus {
        await connections[server.id]?.stop()
        let connection = MCPConnection(config: server, secrets: MCPServerStore.secrets(for: server.id))
        connections[server.id] = connection
        statuses[server.id] = .connecting

        do {
            try await Self.withTimeout(Self.toolsTimeout, "connecting") {
                try await connection.start()
            }

            let status = MCPServerStatus.ready(toolCount: await connection.tools.count)
            statuses[server.id] = status
            return status
        } catch {
            await connection.stop()
            connections[server.id] = nil
            let status = MCPServerStatus.failed(error.localizedDescription)
            statuses[server.id] = status
            return status
        }
    }

    /// The names of a server's tools, once it has connected.
    func toolNames(of serverID: String) async -> [String] {
        await connections[serverID]?.tools.map(\.name) ?? []
    }

    func status(of server: MCPServerConfig) -> MCPServerStatus {
        server.isEnabled ? statuses[server.id] ?? .connecting : .off
    }

    /// Stops servers that were turned off or removed, and restarts any whose settings changed.
    private func syncConnections(with servers: [MCPServerConfig]) {
        let wanted = Dictionary(uniqueKeysWithValues: servers.map { ($0.id, $0) })

        for (id, connection) in connections {
            let secrets = MCPServerStore.secrets(for: id)

            // Tools allowed to run without asking don't change how it connects.
            var current = connection.config
            current.alwaysAllowedTools = wanted[id]?.alwaysAllowedTools ?? []

            if wanted[id] != current || secrets != connection.secrets {
                connections[id] = nil
                Task { await connection.stop() }
            }
        }

        for server in servers where connections[server.id] == nil {
            connections[server.id] = MCPConnection(config: server, secrets: MCPServerStore.secrets(for: server.id))
        }
    }

    // MARK: - Names

    /// Letters, digits, `_` and `-`, which every provider accepts in a tool name.
    nonisolated static func slug(_ name: String) -> String {
        let allowed = name.map { character -> Character in
            (character.isASCII && (character.isLetter || character.isNumber)) || character == "_" || character == "-" ? character : "_"
        }

        return String(allowed)
    }

    nonisolated static func uniqueName(_ name: String, in used: inout Set<String>) -> String {
        var candidate = String(name.prefix(64))
        var number = 2

        while used.contains(candidate) {
            let suffix = "_\(number)"
            candidate = String(name.prefix(64 - suffix.count)) + suffix
            number += 1
        }

        used.insert(candidate)
        return candidate
    }

    nonisolated static func withTimeout<T: Sendable>(
        _ seconds: TimeInterval,
        _ what: String,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }

            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw MCPError.timedOut(what)
            }

            defer { group.cancelAll() }

            guard let result = try await group.next() else {
                throw MCPError.timedOut(what)
            }

            return result
        }
    }
}
