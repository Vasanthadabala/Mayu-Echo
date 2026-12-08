import Foundation

/// An MCP server the user connected: a program on this Mac the app starts, or a server at an
/// address. Its tools are offered to the agent in every chat.
nonisolated struct MCPServerConfig: Codable, Identifiable, Hashable, Sendable {
    enum Transport: String, Codable, CaseIterable, Sendable {
        /// A program the app starts, talking over its standard input and output.
        case stdio
        /// A server at a URL, using MCP's Streamable HTTP.
        case http
    }

    var id = UUID().uuidString
    var name: String
    var transport: Transport
    /// For `stdio`: the program, such as `npx` or a full path.
    var command = ""
    var arguments: [String] = []
    /// For `http`.
    var url = ""
    var isEnabled = true
    /// Tools the user chose to run without being asked, by their names on the server.
    var alwaysAllowedTools: [String] = []

    /// What the agent's tool names start with for this server: its name in lowercase letters,
    /// digits and underscores, so `mcp__github__create_issue`.
    var toolPrefix: String {
        let slug = name.lowercased().map { character -> Character in
            character.isLetter && character.isASCII || character.isNumber && character.isASCII ? character : "_"
        }
        let collapsed = String(slug)
            .split(separator: "_", omittingEmptySubsequences: true)
            .joined(separator: "_")

        return "mcp__\(collapsed.isEmpty ? "server" : String(collapsed.prefix(20)))__"
    }

    /// What it runs or where it is, for its row in Settings.
    var location: String {
        switch transport {
        case .stdio: return ([command] + arguments).joined(separator: " ")
        case .http: return url
        }
    }
}

/// What a server needs that shouldn't sit in a settings file: its environment variables
/// (often API keys) and HTTP headers (often a token). Kept in the keychain.
nonisolated struct MCPServerSecrets: Codable, Hashable, Sendable {
    var environment: [String: String] = [:]
    var headers: [String: String] = [:]
}

/// The servers the user connected.
nonisolated enum MCPServerStore {
    static let didChange = Notification.Name("mayu.mcp.servers.didChange")
    private static let storageKey = "mayu.mcp.servers.v1"

    static func all() -> [MCPServerConfig] {
        guard let data = AppEnvironment.defaults.data(forKey: storageKey),
              let servers = try? JSONDecoder().decode([MCPServerConfig].self, from: data) else {
            return []
        }

        return servers
    }

    static func save(_ servers: [MCPServerConfig]) {
        if let data = try? JSONEncoder().encode(servers) {
            AppEnvironment.defaults.set(data, forKey: storageKey)
        }

        notify()
    }

    /// Adds the server, or updates the one with the same ID.
    static func upsert(_ server: MCPServerConfig, secrets: MCPServerSecrets?) {
        var servers = all()

        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            servers[index] = server
        } else {
            servers.append(server)
        }

        if let secrets {
            saveSecrets(secrets, for: server.id)
        }

        save(servers)
    }

    static func remove(_ server: MCPServerConfig) {
        save(all().filter { $0.id != server.id })
        KeychainStore.delete(forAccount: secretsAccount(server.id))
    }

    static func secrets(for serverID: String) -> MCPServerSecrets {
        guard let text = KeychainStore.read(forAccount: secretsAccount(serverID)),
              let secrets = try? JSONDecoder().decode(MCPServerSecrets.self, from: Data(text.utf8)) else {
            return MCPServerSecrets()
        }

        return secrets
    }

    /// Lets one tool run without asking from now on.
    static func alwaysAllow(tool: String, onServer serverID: String) {
        var servers = all()

        guard let index = servers.firstIndex(where: { $0.id == serverID }),
              !servers[index].alwaysAllowedTools.contains(tool) else {
            return
        }

        servers[index].alwaysAllowedTools.append(tool)
        save(servers)
    }

    private static func saveSecrets(_ secrets: MCPServerSecrets, for serverID: String) {
        let account = secretsAccount(serverID)

        guard secrets != MCPServerSecrets(),
              let data = try? JSONEncoder().encode(secrets) else {
            KeychainStore.delete(forAccount: account)
            return
        }

        KeychainStore.save(String(decoding: data, as: UTF8.self), forAccount: account)
    }

    private static func secretsAccount(_ serverID: String) -> String {
        "mcp.\(serverID)"
    }

    private static func notify() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    // MARK: - Importing

    enum ImportError: LocalizedError {
        case notJSON
        case noServers

        var errorDescription: String? {
            switch self {
            case .notJSON: return "That isn’t JSON. Paste the whole configuration, starting with {."
            case .noServers: return "No servers were found. Expected an “mcpServers” object, as Claude and Cursor use."
            }
        }
    }

    /// Reads servers from the configuration Claude, Claude Code, Cursor and others use:
    /// `{"mcpServers": {"name": {"command": …, "args": […], "env": {…}}}}`, or
    /// `{"url": …, "headers": {…}}` for a server at an address.
    static func parseImport(_ text: String) throws -> [(server: MCPServerConfig, secrets: MCPServerSecrets)] {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            throw ImportError.notJSON
        }

        // The whole file, or just the servers.
        let entries = (object["mcpServers"] ?? object["servers"]) as? [String: Any] ?? object

        let servers = entries
            .sorted { $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending }
            .compactMap { name, value -> (MCPServerConfig, MCPServerSecrets)? in
                guard let fields = value as? [String: Any] else {
                    return nil
                }

                let strings = { (key: String) -> [String: String] in
                    (fields[key] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
                }
                let secrets = MCPServerSecrets(environment: strings("env"), headers: strings("headers"))
                let isEnabled = !(fields["disabled"] as? Bool ?? false)

                if let url = (fields["url"] ?? fields["serverUrl"]) as? String, !url.isEmpty {
                    return (MCPServerConfig(name: name, transport: .http, url: url, isEnabled: isEnabled), secrets)
                }

                guard let command = fields["command"] as? String, !command.isEmpty else {
                    return nil
                }

                let arguments = (fields["args"] as? [Any] ?? []).compactMap { $0 as? String }
                return (MCPServerConfig(name: name, transport: .stdio, command: command, arguments: arguments, isEnabled: isEnabled), secrets)
            }

        guard !servers.isEmpty else {
            throw ImportError.noServers
        }

        return servers
    }
}
