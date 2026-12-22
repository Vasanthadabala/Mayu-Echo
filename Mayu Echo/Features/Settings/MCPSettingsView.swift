import SwiftUI

/// Settings › MCP servers: the servers whose tools the agent can use.
struct MCPSettings: View {
    @State private var servers = MCPServerStore.all()
    @State private var editing: MCPServerDraft?
    @State private var isImporting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(
                "MCP servers",
                footer: "The agent can use these servers’ tools in every chat. Tools that change something ask first, unless the chat is in Auto or you chose Always Allow. Tools that only read run without asking. Keys and tokens are kept in your keychain."
            ) {
                if servers.isEmpty {
                    Text("No servers yet. Add one, or import a configuration you already use in another app.")
                        .font(.system(size: 13))
                        .foregroundStyle(Color.mayuSecondary)
                        .padding(.vertical, 12)
                }

                ForEach(servers) { server in
                    MCPServerRow(
                        server: server,
                        toggle: { setEnabled(server, $0) },
                        askAgain: { askAgain(server) },
                        edit: { editing = MCPServerDraft(server) },
                        remove: { MCPServerStore.remove(server) }
                    )
                }

                HStack(spacing: 8) {
                    Button("Add Server…") { editing = MCPServerDraft() }
                        .buttonStyle(.mayuSecondary)
                    Button("Import JSON…") { isImporting = true }
                        .buttonStyle(.mayuQuiet)
                    Spacer()
                }
                .padding(.vertical, 10)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: MCPServerStore.didChange)) { _ in
            servers = MCPServerStore.all()
        }
        .sheet(item: $editing) { draft in
            MCPServerEditor(draft: draft) { saved in
                MCPServerStore.upsert(saved.server, secrets: saved.secrets)
                editing = nil
            } cancel: {
                editing = nil
            }
        }
        .sheet(isPresented: $isImporting) {
            MCPImportSheet { imported in
                for item in imported {
                    MCPServerStore.upsert(item.server, secrets: item.secrets)
                }

                isImporting = false
            } cancel: {
                isImporting = false
            }
        }
    }

    private func setEnabled(_ server: MCPServerConfig, _ isEnabled: Bool) {
        var changed = server
        changed.isEnabled = isEnabled
        MCPServerStore.upsert(changed, secrets: nil)
    }

    /// Takes back every Always Allow given to the server's tools.
    private func askAgain(_ server: MCPServerConfig) {
        var changed = server
        changed.alwaysAllowedTools = []
        MCPServerStore.upsert(changed, secrets: nil)
    }
}

/// One server: its name, what it runs or where it is, whether it's working, and a switch.
private struct MCPServerRow: View {
    let server: MCPServerConfig
    let toggle: (Bool) -> Void
    let askAgain: () -> Void
    let edit: () -> Void
    let remove: () -> Void
    @State private var status: MCPServerStatus = .connecting
    @State private var toolNames: [String] = []
    @State private var showsTools = false
    @State private var isConfirmingRemove = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(server.name)
                        .font(.system(size: 13.5, weight: .medium))

                    Text(server.location)
                        .font(.mayuCodeSmall)
                        .foregroundStyle(Color.mayuSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    statusLine
                }

                Spacer(minLength: 12)

                Menu {
                    Button("Check Connection", systemImage: "arrow.clockwise") {
                        Task { await check() }
                    }
                    Button("Edit…", systemImage: "pencil", action: edit)
                    Divider()
                    Button("Remove…", systemImage: "trash", role: .destructive) {
                        isConfirmingRemove = true
                    }
                } label: {
                    Label("More for \(server.name)", systemImage: "ellipsis")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(IconButtonStyle(size: 26))
                .fixedSize()
                .help("More")
                .confirmationDialog(
                    "Remove \(server.name)?",
                    isPresented: $isConfirmingRemove,
                    titleVisibility: .visible
                ) {
                    Button("Remove", role: .destructive, action: remove)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Chats can’t use its tools any more, and the keys saved for it are deleted from your keychain.")
                }

                Toggle(server.name, isOn: Binding(get: { server.isEnabled }, set: toggle))
                    .toggleStyle(.switch)
                    .labelsHidden()
            }

            if !server.alwaysAllowedTools.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Always allowed: \(server.alwaysAllowedTools.joined(separator: ", "))")
                        .font(.mayuCaption)
                        .foregroundStyle(Color.mayuSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Button("Ask Again", action: askAgain)
                        .font(.mayuCaption)
                        .buttonStyle(.mayuText)
                        .help("Ask before these tools run")
                }
            }

            if showsTools, !toolNames.isEmpty {
                Text(toolNames.joined(separator: ", "))
                    .font(.mayuCodeSmall)
                    .foregroundStyle(Color.mayuSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 10)
        .task(id: server) {
            await check()
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        switch status {
        case .off:
            Text("Off")
                .font(.mayuCaption)
                .foregroundStyle(Color.mayuTertiary)
        case .connecting:
            HStack(spacing: 6) {
                InlineSpinner()
                Text("Connecting…")
            }
            .font(.mayuCaption)
            .foregroundStyle(Color.mayuSecondary)
        case .ready(let count):
            Button {
                withAnimation(.mayuSmooth) {
                    showsTools.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.mayuAdded)
                        .frame(width: 6, height: 6)
                    Text(count == 1 ? "Connected · 1 tool" : "Connected · \(count) tools")

                    if count > 0 {
                        DisclosureChevron(isExpanded: showsTools)
                    }
                }
                .font(.mayuCaption)
            }
            .buttonStyle(.mayuText)
            // Nothing to open without tools, but it's still connected, so it isn't faded.
            .allowsHitTesting(count > 0)
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .font(.mayuCaption)
                .foregroundStyle(Color.mayuCaution)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private func check() async {
        guard server.isEnabled else {
            status = .off
            return
        }

        status = .connecting
        status = await MCPRegistry.shared.check(server)
        toolNames = await MCPRegistry.shared.toolNames(of: server.id)
    }
}

/// A server being added or changed, as the editor shows it.
struct MCPServerDraft: Identifiable {
    let id: String
    var isNew: Bool
    var name: String
    var transport: MCPServerConfig.Transport
    var command: String
    /// One argument a line, so ones with spaces stay whole.
    var arguments: String
    var url: String
    /// `KEY=value`, one a line.
    var environment: String
    /// `Name: value`, one a line.
    var headers: String
    var original: MCPServerConfig?

    init(_ server: MCPServerConfig? = nil) {
        let secrets = server.map { MCPServerStore.secrets(for: $0.id) } ?? MCPServerSecrets()
        id = server?.id ?? UUID().uuidString
        isNew = server == nil
        name = server?.name ?? ""
        transport = server?.transport ?? .stdio
        command = server?.command ?? ""
        arguments = server?.arguments.joined(separator: "\n") ?? ""
        url = server?.url ?? ""
        environment = secrets.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
        headers = secrets.headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
        original = server
    }

    var isComplete: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !(transport == .stdio ? command : url).trimmingCharacters(in: .whitespaces).isEmpty
    }

    var result: (server: MCPServerConfig, secrets: MCPServerSecrets) {
        var server = original ?? MCPServerConfig(id: id, name: name, transport: transport)
        server.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        server.transport = transport
        server.command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        server.arguments = arguments.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        server.url = url.trimmingCharacters(in: .whitespacesAndNewlines)

        return (server, MCPServerSecrets(
            environment: Self.pairs(environment, separator: "="),
            headers: Self.pairs(headers, separator: ":")
        ))
    }

    static func pairs(_ text: String, separator: Character) -> [String: String] {
        var result: [String: String] = [:]

        for line in text.split(whereSeparator: \.isNewline) {
            guard let index = line.firstIndex(of: separator) else {
                continue
            }

            let key = line[..<index].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: index)...].trimmingCharacters(in: .whitespaces)

            if !key.isEmpty {
                result[key] = value
            }
        }

        return result
    }
}

private struct MCPServerEditor: View {
    @State var draft: MCPServerDraft
    let save: ((server: MCPServerConfig, secrets: MCPServerSecrets)) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(draft.isNew ? "Add MCP Server" : "Edit \(draft.name)")
                .font(.system(size: 15, weight: .semibold))

            field("Name") {
                line(TextField("Name", text: $draft.name, prompt: Text("GitHub")))
                    .font(.mayuLabel)
            }

            Picker("Type", selection: $draft.transport) {
                Text("Program on this Mac").tag(MCPServerConfig.Transport.stdio)
                Text("Server at a URL").tag(MCPServerConfig.Transport.http)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch draft.transport {
            case .stdio:
                field("Command", note: "Runs in a login shell, so npx, uvx and docker are found as in Terminal.") {
                    line(TextField("Command", text: $draft.command, prompt: Text("npx")))
                        .font(.mayuCodeText)
                }

                field("Arguments", note: "One a line.") {
                    editor($draft.arguments, prompt: "-y\n@modelcontextprotocol/server-github")
                }

                field("Environment", note: "KEY=value, one a line. Kept in your keychain.") {
                    editor($draft.environment, prompt: "GITHUB_PERSONAL_ACCESS_TOKEN=…")
                }
            case .http:
                field("URL") {
                    // Verbatim, because an address in ordinary text turns into a blue link.
                    line(TextField("URL", text: $draft.url, prompt: Text(verbatim: "https://example.com/mcp")))
                        .font(.mayuCodeText)
                }

                field("Headers", note: "Name: value, one a line. Kept in your keychain.") {
                    editor($draft.headers, prompt: "Authorization: Bearer …")
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .buttonStyle(.mayuQuiet)
                    .keyboardShortcut(.cancelAction)
                Button(draft.isNew ? "Add" : "Save") { save(draft.result) }
                    .buttonStyle(.mayuPrimary)
                    .disabled(!draft.isComplete)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 480)
    }

    private func field(_ title: String, note: String? = nil, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.mayuSecondary)

            content()

            if let note {
                Text(note)
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuTertiary)
            }
        }
    }

    /// A field for one line, in the same box as the editors below it.
    private func line(_ field: TextField<Text>) -> some View {
        field
            .textFieldStyle(.plain)
            .padding(.horizontal, 11)
            .frame(height: 30)
            .mayuField()
    }

    private func editor(_ text: Binding<String>, prompt: String) -> some View {
        TextEditor(text: text)
            .font(.mayuCodeText)
            .scrollContentBackground(.hidden)
            .padding(6)
            .frame(height: 64)
            .mayuField()
            .overlay(alignment: .topLeading) {
                if text.wrappedValue.isEmpty {
                    Text(prompt)
                        .font(.mayuCodeText)
                        // As faint as a field's own example, so it doesn't look filled in.
                        .foregroundStyle(Color(nsColor: .placeholderTextColor))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .allowsHitTesting(false)
                }
            }
    }
}

/// Paste the `mcpServers` configuration another app uses.
private struct MCPImportSheet: View {
    let save: ([(server: MCPServerConfig, secrets: MCPServerSecrets)]) -> Void
    let cancel: () -> Void
    @State private var text = ""

    private var parsed: Result<[(server: MCPServerConfig, secrets: MCPServerSecrets)], Error>? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : Result { try MCPServerStore.parseImport(text) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Import MCP Servers")
                .font(.system(size: 15, weight: .semibold))

            Text("Paste an “mcpServers” configuration, such as the mcp.json or .mcp.json file from another app.")
                .font(.system(size: 12.5))
                .foregroundStyle(Color.mayuSecondary)
                .fixedSize(horizontal: false, vertical: true)

            TextEditor(text: $text)
                .font(.mayuCodeText)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(height: 220)
                .mayuField()

            switch parsed {
            case .success(let servers):
                Text(servers.count == 1 ? "1 server: \(servers[0].server.name)" : "\(servers.count) servers: \(servers.map(\.server.name).joined(separator: ", "))")
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuSecondary)
            case .failure(let error):
                Text(error.localizedDescription)
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuCaution)
            case nil:
                EmptyView()
            }

            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .buttonStyle(.mayuQuiet)
                    .keyboardShortcut(.cancelAction)
                Button("Import") {
                    if case .success(let servers) = parsed {
                        save(servers)
                    }
                }
                .buttonStyle(.mayuPrimary)
                .disabled({ if case .success = parsed { return false } else { return true } }())
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 520)
    }
}
