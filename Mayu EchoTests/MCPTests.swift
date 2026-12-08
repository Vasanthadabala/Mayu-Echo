import Foundation
import Testing
@testable import Mayu_Echo

struct MCPTests {
    // MARK: - Importing

    @Test func importsClaudeAndCursorConfigurations() throws {
        let servers = try MCPServerStore.parseImport("""
        {
          "mcpServers": {
            "github": {
              "command": "npx",
              "args": ["-y", "@modelcontextprotocol/server-github"],
              "env": { "GITHUB_PERSONAL_ACCESS_TOKEN": "secret" }
            },
            "linear": { "url": "https://mcp.linear.app/mcp", "headers": { "Authorization": "Bearer token" } },
            "off": { "command": "uvx", "args": ["thing"], "disabled": true },
            "broken": { "args": ["no command"] }
          }
        }
        """)

        #expect(servers.map(\.server.name) == ["github", "linear", "off"])
        #expect(servers[0].server.transport == .stdio)
        #expect(servers[0].server.arguments == ["-y", "@modelcontextprotocol/server-github"])
        #expect(servers[0].secrets.environment == ["GITHUB_PERSONAL_ACCESS_TOKEN": "secret"])
        #expect(servers[1].server.transport == .http)
        #expect(servers[1].secrets.headers == ["Authorization": "Bearer token"])
        #expect(!servers[2].server.isEnabled)
    }

    @Test func importAcceptsJustTheServers() throws {
        let servers = try MCPServerStore.parseImport(#"{"files": {"command": "npx", "args": ["server-files", "/tmp"]}}"#)
        #expect(servers.map(\.server.name) == ["files"])
    }

    @Test func importExplainsWhatsWrong() {
        #expect(throws: MCPServerStore.ImportError.notJSON) { try MCPServerStore.parseImport("mcpServers: github") }
        #expect(throws: MCPServerStore.ImportError.noServers) { try MCPServerStore.parseImport(#"{"mcpServers": {}}"#) }
    }

    // MARK: - Names

    @Test func toolNamesAreSafeForEveryProvider() {
        let server = MCPServerConfig(name: "My GitHub (work)", transport: .stdio)
        #expect(server.toolPrefix == "mcp__my_github_work__")
        #expect(MCPRegistry.slug("create.issue/now") == "create_issue_now")

        var used: Set<String> = []
        let first = MCPRegistry.uniqueName("mcp__a__" + String(repeating: "x", count: 80), in: &used)
        let second = MCPRegistry.uniqueName("mcp__a__" + String(repeating: "x", count: 80), in: &used)
        #expect(first.count == 64 && second.count == 64)
        #expect(first != second && second.hasSuffix("_2"))
    }

    @Test func stepsSayWhichServerWasUsed() {
        let call = ToolCallRequest(id: "1", name: "mcp__github__create_issue", argumentsJSON: "{}")
        #expect(ToolCallSummary(call: call).title == "Used create issue on github")
    }

    // MARK: - Results

    @Test func resultsBecomeText() {
        #expect(MCPToolResult.text(from: ["content": [["type": "text", "text": "one"], ["type": "text", "text": "two"]]]) == "one\n\ntwo")
        #expect(MCPToolResult.text(from: ["content": [["type": "text", "text": "no"]], "isError": true]) == "Error: no")
        #expect(MCPToolResult.text(from: ["content": [["type": "image", "data": "…", "mimeType": "image/png"]]]).contains("an image (image/png)"))
        #expect(MCPToolResult.text(from: ["structuredContent": ["b": 2, "a": 1]]) == #"{"a":1,"b":2}"#)
        #expect(MCPToolResult.text(from: [:]) == "(The tool returned nothing.)")
    }

    @Test func serverToolsAreOfferedInEveryFormat() {
        let tool = ExternalToolSpec(
            name: "mcp__files__read", description: "[files] Reads", inputSchemaJSON: #"{"$schema":"x","type":"object","properties":{"path":{"type":"string"}}}"#,
            isReadOnly: true, serverID: "s", serverName: "files", toolName: "read"
        )

        let openAI = ProjectAgentTools.toolSchemas(for: .none, external: [tool])
        let anthropic = ProjectAgentTools.anthropicToolSchemas(for: .none, external: [tool])
        let responses = ProjectAgentTools.responsesToolSchemas(for: .none, external: [tool])

        let function = (openAI.first?["function"] as? [String: Any])
        #expect(function?["name"] as? String == "mcp__files__read")
        #expect((function?["parameters"] as? [String: Any])?["$schema"] == nil)
        #expect(anthropic.first?["input_schema"] != nil)
        #expect(responses.first?["name"] as? String == "mcp__files__read")
        #expect(LocalToolProtocol.systemInstructions(for: .none, external: [tool]).contains("mcp__files__read"))
    }

    // MARK: - A real server

    private static let fakeServer = #"""
    import sys, json
    for line in sys.stdin:
        msg = json.loads(line)
        if "id" not in msg:
            continue
        method = msg["method"]
        if method == "initialize":
            result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fake", "version": "1"}}
        elif method == "tools/list":
            result = {"tools": [
                {"name": "echo", "description": "Echoes text", "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}}, "annotations": {"readOnlyHint": True}},
                {"name": "fail", "description": "Always fails", "inputSchema": {"type": "object"}}
            ]}
        elif method == "tools/call":
            params = msg["params"]
            if params["name"] == "echo":
                result = {"content": [{"type": "text", "text": "echo: " + params["arguments"].get("text", "") + " " + __import__("os").environ.get("FAKE_SECRET", "")}]}
            else:
                result = {"content": [{"type": "text", "text": "it broke"}], "isError": True}
        else:
            print(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "error": {"code": -32601, "message": "no"}}), flush=True)
            continue
        print("a log line that isn't a message", flush=True)
        print(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": result}), flush=True)
    """#

    @Test func talksToAProgramOverStandardInputAndOutput() async throws {
        let server = MCPServerConfig(name: "fake", transport: .stdio, command: "python3", arguments: ["-u", "-c", Self.fakeServer])
        let connection = MCPConnection(config: server, secrets: MCPServerSecrets(environment: ["FAKE_SECRET": "s3cret"]))

        try await connection.start()
        let tools = await connection.tools

        #expect(tools.map(\.name) == ["echo", "fail"])
        #expect(tools.map(\.isReadOnly) == [true, false])

        let echoed = try await connection.callTool(named: "echo", argumentsJSON: #"{"text":"hi"}"#)
        #expect(echoed == "echo: hi s3cret")

        let failed = try await connection.callTool(named: "fail", argumentsJSON: "{}")
        #expect(failed == "Error: it broke")

        await connection.stop()
    }

    @Test func saysWhyAProgramCouldntStart() async {
        let server = MCPServerConfig(name: "missing", transport: .stdio, command: "mayu-no-such-command-xyz")
        let connection = MCPConnection(config: server, secrets: MCPServerSecrets())

        await #expect(throws: MCPError.self) {
            try await connection.start()
        }
    }
}
