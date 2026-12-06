import Combine
import SwiftUI

/// Commands the user types in the Terminal panel, run in the project like they would be in
/// Terminal. Each runs in its own shell, so `cd` is remembered here and used for the next one.
@MainActor
final class TerminalSession: ObservableObject {
    struct Entry: Identifiable, Equatable {
        let id = UUID()
        let command: String
        let directory: String
        var output = ""
        var isRunning = true
        /// Why it ended, if it didn't finish normally or failed.
        var note: String?
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var directory: String
    private(set) var history: [String] = []

    let projectPath: String
    private let bookmarkData: Data?
    private var task: Task<Void, Never>?

    /// Keeps the end of a long output, which is where errors usually are.
    private static let outputLimit = 200_000

    init(projectPath: String, bookmarkData: Data?) {
        self.projectPath = projectPath
        self.bookmarkData = bookmarkData
        directory = projectPath
    }

    var isRunning: Bool {
        entries.last?.isRunning == true
    }

    /// The folder for the prompt: the project's name, then the path inside it.
    var promptDirectory: String {
        let name = (projectPath as NSString).lastPathComponent
        let relative = ProjectFileAccess.relativePath(directory, projectRoot: projectPath)
        return directory == projectPath || relative.isEmpty || relative == "." ? name : "\(name)/\(relative)"
    }

    func run(_ command: String) {
        let command = command.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !command.isEmpty, !isRunning else {
            return
        }

        if history.last != command {
            history.append(command)
        }

        if command == "clear" {
            clear()
            return
        }

        entries.append(Entry(command: command, directory: directory))
        let id = entries[entries.count - 1].id
        let changesDirectory = Self.isDirectoryChange(command)
        // `cd` runs in a shell too, which understands quotes and ~, then reports where it is.
        let shellCommand = changesDirectory ? "\(command) && pwd" : command
        let directory = directory
        let bookmarkData = bookmarkData

        task = Task { [weak self] in
            let result = await TerminalCommandRunner().run(
                command: shellCommand,
                workingDirectoryPath: directory,
                bookmarkData: bookmarkData,
                timeout: TerminalCommandRunner.maximumTimeout
            ) { chunk in
                Task { @MainActor [weak self] in
                    guard !changesDirectory else {
                        return
                    }

                    self?.append(chunk, to: id)
                }
            }

            self?.finish(id, result: result, changesDirectory: changesDirectory)
        }
    }

    func stop() {
        task?.cancel()
    }

    func clear() {
        guard !isRunning else {
            return
        }

        entries = []
    }

    private func append(_ chunk: String, to id: Entry.ID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            return
        }

        entries[index].output += chunk

        if entries[index].output.count > Self.outputLimit {
            entries[index].output = "…\n" + String(entries[index].output.suffix(Self.outputLimit))
        }
    }

    private func finish(_ id: Entry.ID, result: TerminalCommandResult, changesDirectory: Bool) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            return
        }

        entries[index].isRunning = false

        if changesDirectory {
            if result.exitCode == 0,
               let path = result.standardOutput.split(separator: "\n").last.map(String.init), !path.isEmpty {
                directory = path
            } else {
                entries[index].output = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        switch result.ending {
        case .cancelled:
            entries[index].note = "Stopped"
        case .timedOut:
            entries[index].note = "Stopped after \(Int(TerminalCommandRunner.maximumTimeout / 60)) minutes"
        case .exited:
            if result.exitCode != 0 {
                entries[index].note = "Exited with code \(result.exitCode)"
            }
        }
    }

    /// Only a plain `cd`, since `cd x && make` changes nothing after it.
    nonisolated static func isDirectoryChange(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        let isCD = trimmed == "cd" || trimmed.hasPrefix("cd ")
        return isCD && !CommandPolicy.containsShellOperators(trimmed)
    }
}

/// A terminal for the project, beside the chat.
struct TerminalPanel: View {
    @ObservedObject var session: TerminalSession
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.showSettings) private var showSettings
    @State private var input = ""
    /// Which earlier command ↑ and ↓ have reached. Nil while typing a new one.
    @State private var historyIndex: Int?
    @FocusState private var isInputFocused: Bool

    private static let bottomID = "terminal-bottom"

    var body: some View {
        if appSettings.allowTerminalCommands {
            VStack(spacing: 0) {
                scrollback
                Hairline()
                inputRow
            }
            .background(Color.mayuCode)
            .onAppear { isInputFocused = true }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "terminal")
                    .font(.system(size: 22))
                    .foregroundStyle(Color.mayuTertiary)

                Text("Terminal commands are turned off.")
                    .font(.mayuLabel)

                Button("Open Agent Settings") { showSettings(.agent) }
                    .buttonStyle(.mayuSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var scrollback: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if session.entries.isEmpty {
                        Text("Commands run in \(session.promptDirectory), as they would in Terminal. Programs that take over the whole screen, like vim, don’t work here.")
                            .font(.mayuCaption)
                            .foregroundStyle(Color.mayuTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    ForEach(session.entries) { entry in
                        TerminalEntryView(entry: entry, stop: session.stop)
                    }

                    Color.clear
                        .frame(height: 1)
                        .id(Self.bottomID)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: session.entries) {
                proxy.scrollTo(Self.bottomID, anchor: .bottom)
            }
        }
        .contentShape(.rect)
        .onTapGesture { isInputFocused = true }
    }

    private var inputRow: some View {
        HStack(spacing: 8) {
            Text("\(session.promptDirectory) $")
                .foregroundStyle(Color.mayuSecondary)
                .lineLimit(1)
                .truncationMode(.head)
                .layoutPriority(-1)

            TextField("Command", text: $input)
                .textFieldStyle(.plain)
                .focused($isInputFocused)
                .disabled(session.isRunning)
                .onSubmit(run)
                .onKeyPress(.upArrow) {
                    recall(-1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    recall(1)
                    return .handled
                }
                .accessibilityLabel("Command")

            if session.isRunning {
                Button("Stop", action: session.stop)
                    .buttonStyle(.mayuSecondary)
                    .keyboardShortcut(".", modifiers: [.control])
            } else {
                IconButton("Clear", systemImage: "trash", size: 24, action: session.clear)
                    .disabled(session.entries.isEmpty)
            }
        }
        .font(.mayuCodeText)
        .padding(.horizontal, 12)
        .frame(height: 40)
    }

    private func run() {
        session.run(input)
        input = ""
        historyIndex = nil
        isInputFocused = true
    }

    private func recall(_ step: Int) {
        let history = session.history

        guard !history.isEmpty else {
            return
        }

        let index = (historyIndex ?? history.count) + step

        if index >= history.count {
            historyIndex = nil
            input = ""
        } else {
            historyIndex = max(index, 0)
            input = history[max(index, 0)]
        }
    }
}

private struct TerminalEntryView: View {
    let entry: TerminalSession.Entry
    let stop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("$ \(entry.command)")
                    .fontWeight(.semibold)
                    .textSelection(.enabled)

                if entry.isRunning {
                    InlineSpinner()
                }
            }

            if !entry.output.isEmpty {
                Text(entry.output.trimmingCharacters(in: .newlines))
                    .foregroundStyle(Color.mayuSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let note = entry.note {
                Text(note)
                    .font(.mayuCaption)
                    .foregroundStyle(Color.mayuTertiary)
            }
        }
        .font(.mayuCodeSmall)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
